//
//  BTPeer.m
//  bitheri
//
//  Copyright 2014 http://Bither.net
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//    http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//
//  Copyright (c) 2013-2014 Aaron Voisine <voisine@gmail.com>
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.

#import "BTPeer.h"
#import "BTBloomFilter.h"
#import "BTTx.h"
#import "BTBlock.h"
#import <arpa/inet.h>
#import <time.h>
#import "BTSettings.h"
#import "BTPeerProvider.h"
#import "BTTxProvider.h"
#import "BTScript.h"
#import "BTBlockChain.h"
#import "BTBlockProvider.h"
#import "BTPeerManager.h"
#import "BTOut.h"
#import "BTAddressManager.h"
#import "BTIn.h"

#define GET_BLOCK_DATA_PIECE_SIZE (5)
#define MAX_PEER_MANAGER_WAITING_TASK_COUNT (5)
#define PEER_MANAGER_MAX_TASK_CHECKING_INTERVAL (0.1)
#define BLOOMFILTER_UPDATE_BLOCK_INTERVAL (100)
#define PEER_READ_BATCH_MESSAGES 16
#define HEADER_CHECK_WINDOW (5 * 60)
#define MAX_HEADERS_PER_MESSAGE 2000
#define PEER_READ_BATCH_BYTES (256 * 1024)
#define HIGH_FEE_FILTER 1000 // 1 sat/vB in BIP133 sat/kvB


typedef enum {
    error = 0x0,
    tx = 0x1,
    block = 0x2,
    merkleblock = 0x3,
    witness_tx = 0x40000001,
    witness_block = 0x40000002,
    witness_merkleblock = 0x40000003
} inv_t;


// Published records are immutable. Each peer must prove a header linked to an
// offered ancestor, even when the best known chain already covers the wallet tip.
typedef struct {
    uint8_t hash[32], work[32];
    uint32_t bits, time, height;
} BTVerifiedHeader;

// Both checkpoints and resume anchors start on a difficulty boundary. Only the
// last period of a published chain can be short. All published data is immutable.
typedef NSArray<NSData *> BTHeaderChain;

@interface BTHeaderCache : NSObject
@property(nonatomic) uint32_t height;
@property(nonatomic, copy) NSData *checkpointHash;
@property(nonatomic, strong) BTHeaderChain *headers;
- (NSData *)sharePeriod:(NSData *)period;
@end

@implementation BTHeaderCache {
    NSHashTable<NSData *> *_periods;
}

- (instancetype)init {
    if ((self = [super init])) _periods = [NSHashTable weakObjectsHashTable];
    return self;
}

// Compare the entire period, including heights and work. The pool must not
// keep discarded forks alive or affect which chain wins the work comparison.
- (NSData *)sharePeriod:(NSData *)period {
    @synchronized (_periods) {
        NSData *shared = [_periods member:period];
        if (shared) return shared;
        shared = [period copy];
        [_periods addObject:shared];
        return shared;
    }
}
@end

static BTHeaderCache *mainnetCache;

// Bind a probe before opening its socket. A delayed reply can only update its own cache.
static BTHeaderCache *cacheForCheckpoint(BTBlock *checkpoint) {
    @synchronized ([BTPeer class]) {
        if (!checkpoint) return nil;
        if (mainnetCache.height != checkpoint.blockNo || ![mainnetCache.checkpointHash isEqual:checkpoint.blockHash]) {
            mainnetCache = [BTHeaderCache new];
            mainnetCache.height = checkpoint.blockNo;
            mainnetCache.checkpointHash = checkpoint.blockHash;
        }
        return mainnetCache;
    }
}

static NSString *const resumeKey = @"bitheri.mainnet.verifiedHeaders.v1";

static NSUInteger headerCount(BTHeaderChain *headers) {
    if (!headers.count) return 0;
    return (headers.count - 1) * BLOCK_DIFFICULTY_INTERVAL + headers.lastObject.length / sizeof(BTVerifiedHeader);
}

static uint32_t firstHeight(BTHeaderChain *headers) {
    BTVerifiedHeader first;
    if (!headers.count) return 0;
    [headers.firstObject getBytes:&first length:sizeof(first)];
    return first.height;
}

// One writer per probe. Seal and share each period as soon as it is verified,
// even when several peers are still catching up and none has published a tip.
@interface BTHeaderBuilder : NSObject
@property(nonatomic, readonly) NSData *lastWork;
- (instancetype)initWithCache:(BTHeaderCache *)cache;
- (void)reusePrefix:(BTHeaderChain *)headers through:(BTVerifiedHeader)record;
- (void)appendBlock:(BTBlock *)block work:(NSData *)work;
- (BTHeaderChain *)snapshot;
@end

@implementation BTHeaderBuilder {
    BTHeaderCache *_cache;
    NSMutableArray<NSData *> *_complete;
    NSMutableData *_tail;
}

- (instancetype)initWithCache:(BTHeaderCache *)cache {
    if ((self = [super init])) {
        _cache = cache;
        _complete = [NSMutableArray array];
        _tail = [NSMutableData data];
    }
    return self;
}

- (void)reusePrefix:(BTHeaderChain *)headers through:(BTVerifiedHeader)record {
    NSUInteger count = (NSUInteger)record.height - firstHeight(headers) + 1;
    NSUInteger full = count / BLOCK_DIFFICULTY_INTERVAL;
    for (NSUInteger i = 0; i < full; i++) [_complete addObject:headers[i]];
    // The common ancestor may be inside a sealed period on the original chain.
    NSUInteger partial = count % BLOCK_DIFFICULTY_INTERVAL;
    if (partial) [_tail appendBytes:headers[full].bytes length:partial * sizeof(record)];
    _lastWork = [NSData dataWithBytes:record.work length:sizeof(record.work)];
}

- (void)appendBlock:(BTBlock *)block work:(NSData *)work {
    BTVerifiedHeader record;
    memcpy(record.hash, block.blockHash.bytes, sizeof(record.hash));
    memcpy(record.work, work.bytes, sizeof(record.work));
    record.bits = block.blockBits;
    record.time = block.blockTime;
    record.height = block.blockNo;
    [_tail appendBytes:&record length:sizeof(record)];
    _lastWork = work;
    if (_tail.length == BLOCK_DIFFICULTY_INTERVAL * sizeof(record)) {
        [_complete addObject:[_cache sharePeriod:_tail]];
        _tail.length = 0;
    }
}

- (BTHeaderChain *)snapshot {
    if (!_tail.length) return [_complete copy];
    return [_complete arrayByAddingObject:[_tail copy]];
}
@end

static uint32_t resumeStart(uint32_t height, uint32_t checkpoint) {
    return MAX(checkpoint, height - height % BLOCK_DIFFICULTY_INTERVAL - BLOCK_DIFFICULTY_INTERVAL);
}

// Work is specific to the starting height and hash.
static NSData *resumeChecksum(NSData *record, BTBlock *checkpoint) {
    NSMutableData *bound = record.mutableCopy;
    [bound appendUInt32:checkpoint.blockNo];
    [bound appendData:checkpoint.blockHash];
    return bound.SHA256_2;
}

static BOOL getVerifiedHeader(BTHeaderChain *headers, uint32_t height, BTVerifiedHeader *header) {
    uint32_t start = firstHeight(headers);
    if (height < start) return NO;
    NSUInteger index = height - start;
    if (index >= headerCount(headers)) return NO;
    NSData *period = headers[index / BLOCK_DIFFICULTY_INTERVAL];
    [period getBytes:header range:NSMakeRange(index % BLOCK_DIFFICULTY_INTERVAL * sizeof(*header), sizeof(*header))];
    return YES;
}

static NSComparisonResult compareHeaderWork(BTHeaderChain *lhs, BTHeaderChain *rhs) {
    NSData *left = lhs.lastObject, *right = rhs.lastObject;
    if (!left.length || !right.length) return [@(left.length) compare:@(right.length)];
    BTVerifiedHeader a, b;
    [left getBytes:&a range:NSMakeRange(left.length - sizeof(a), sizeof(a))];
    [right getBytes:&b range:NSMakeRange(right.length - sizeof(b), sizeof(b))];
    int order = memcmp(a.work, b.work, 32);
    return order < 0 ? NSOrderedAscending : order > 0 ? NSOrderedDescending : NSOrderedSame;
}

@interface BTPeer () {
    BOOL _readDeferred;
    BTBlock *_verifiedTip, *_restoredTip, *_probeCheckpoint;
    BTHeaderCache *_headerCache;
    BOOL (^_restoreShouldContinue)(void);
    void (^_restoreCompletion)(BOOL);
    BOOL _restoredTipVerified;
    BTHeaderBuilder *_buildingHeaders;
    BTHeaderChain *_baseHeaders;
    NSDictionary<NSData *, NSNumber *> *_locatorHeights;
    NSUInteger _normalHeaderRequests;
    BOOL _waitingForNormalHeaders;
    BOOL _retriedEmptyProbe;
    NSUInteger _relayChecksSinceProgress;
    NSData *_bestHeaderWork;
    BOOL _proofAdvanced;
    NSTimeInterval _headerWindowStart, _headerProgressTime;
    uint32_t _highestHeader, _headersInWindow;
    NSMutableSet<NSData *> *_bulkInventory;
    NSMutableSet<NSData *> *_pendingRelayTxHashes;
    NSTimeInterval _relayTxDeadline;
    NSObject *_relayIdleCheck;
    NSMutableDictionary<NSNumber *, NSData *> *_buildingHistory;
    NSData *_historyTipHash;
    uint32_t _historyHeight, _historyStartHeight, _historyStopHeight;
    NSData *_historyStopHash;
    NSMutableSet<NSData *> *_inventoryDuringProbe;
    NSMutableSet<NSData *> *_inventoryToVerify;
    uint32_t _periodStartTime, _advertisedHeight;
    BOOL _bloomFilterSent;
    int _unrelatedTxRelayCount;
    NSString *_host;
    BOOL _synchronising;
    BOOL _relayTxesBeforeFilter;
    uint32_t _syncStartBlockNo;
    uint32_t _syncStartPeerBlockNo;
    uint32_t _synchronisingBlockCount;
}

@property(atomic, strong) BTHeaderChain *verifiedHeaders;
@property(atomic, copy) NSDictionary<NSNumber *, NSData *> *verifiedHistory;
@property(atomic, readwrite) BOOL checkingMainnetHeaders;
@property(atomic, readwrite) NSTimeInterval lastVerifiedAdvance;
@property(atomic) int64_t feeFilter; // -1 until advertised on this connection
@property(atomic) BOOL pendingBlockData;
@property(atomic) uint32_t announcedHeight;
@property(atomic, readwrite) BTPeerStatus status;
@property(atomic, readwrite) uint32_t versionLastBlock;
@property(atomic) uint32_t incrementalBlockHeight;
@property(atomic, readwrite) NSTimeInterval pingTime;
@property(atomic, readwrite) BOOL connectionFailed;
@property(atomic, readwrite) BOOL connectionInterrupted;
@property(atomic, readwrite) BOOL closedForDownloadSwitch;

@property(nonatomic, strong) NSInputStream *inputStream;
@property(nonatomic, strong) NSOutputStream *outputStream;
@property(nonatomic, strong) NSMutableData *msgHeader, *msgPayload, *outputBuffer;
@property(nonatomic, assign) BOOL sentVerAck, gotVerAck;
@property(nonatomic, assign) uint64_t localNonce;
@property(nonatomic, assign) NSTimeInterval startTime;
@property(nonatomic, strong) BTBlock *currentBlock;
@property(nonatomic, strong) NSMutableOrderedSet *currentBlockHashes, *currentTxHashes, *knownTxHashes;
@property(nonatomic, strong) NSMutableArray *syncBlocks;
@property(nonatomic, strong) NSMutableArray *syncBlockHashes;
@property(nonatomic, strong) NSMutableArray *invBlockHashes;
@property(nonatomic, strong) NSCountedSet *requestedBlockHashes;
@property(nonatomic, assign) uint32_t filterBlockCount;
@property(nonatomic, strong) NSRunLoop *runLoop;
@property(nonatomic, strong) dispatch_queue_t q;
@property(nonatomic, strong) NSMutableDictionary *needToRequestDependencyDict;

@end

@implementation BTPeer

- (instancetype)init {
    if ((self = [super init])) _feeFilter = -1;
    return self;
}

- (instancetype)initWithAddress:(uint32_t)address port:(uint16_t)port timestamp:(NSTimeInterval)timestamp
                       services:(uint64_t)services {
    if (!(self = [self init])) return nil;

    _peerAddress = address;
    _peerPort = ((port == 0) ? (uint16_t) BITCOIN_STANDARD_PORT : port);
    _timestamp = timestamp;
    _peerServices = services;
    _peerConnectedCnt = 0;
    _relayTxesBeforeFilter = YES;

    return self;
}

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
}

- (NSString *)host {
    if (_host == nil) {
        struct in_addr addr = {CFSwapInt32HostToBig(self.peerAddress)};
        char s[INET_ADDRSTRLEN];

        _host = [NSString stringWithUTF8String:inet_ntop(AF_INET, &addr, s, INET_ADDRSTRLEN)];
    }
    return _host;
}

- (void)verifyRestoredTip:(BTBlock *)tip completion:(void (^)(BOOL))completion {
    [self verifyRestoredTip:tip checkpoint:BTBlockChain.instance.spvCheckpoint completion:completion];
}

- (void)verifyRestoredTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint completion:(void (^)(BOOL))completion {
    [self verifyRestoredTip:tip checkpoint:checkpoint shouldContinue:nil completion:completion];
}

- (void)verifyRestoredTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint
          shouldContinue:(BOOL (^)(void))shouldContinue completion:(void (^)(BOOL))completion {
    if (self.status != BTPeerStatusDisconnected || _restoreCompletion || self.delegate) {
        completion(NO);
        return;
    }
    _restoredTipVerified = NO;
    _probeCheckpoint = checkpoint;
    _headerCache = cacheForCheckpoint(checkpoint);
    _restoredTip = tip;
    _restoreShouldContinue = [shouldContinue copy];
    _restoreCompletion = [completion copy];
    [self connectPeer];
}

- (void)connectPeer {
    if (self.status != BTPeerStatusDisconnected) return;

    // The manager owns retries. A per-socket observer could reopen a discarded peer.
    self.connectionFailed = NO;
    self.connectionInterrupted = NO;
    self.closedForDownloadSwitch = NO;
    self.sentVerAck = self.gotVerAck = NO;
    self.feeFilter = -1;
    self.pendingBlockData = NO;
    _suggestedCheckpoint = nil;
    _verifiedTip = nil;
    self.verifiedHeaders = nil;
    self.verifiedHistory = nil;
    _buildingHistory = nil;
    _historyTipHash = nil;
    @synchronized (self) {
        self.versionLastBlock = 0;
        self.incrementalBlockHeight = 0;
        _bulkInventory = nil;
        _pendingRelayTxHashes = nil;
        _relayTxDeadline = 0;
        _relayIdleCheck = nil;
    }
    self.checkingMainnetHeaders = NO;
    self.announcedHeight = 0;
    _buildingHeaders = nil;
    _baseHeaders = nil;
    _locatorHeights = nil;
    _normalHeaderRequests = 0;
    _relayChecksSinceProgress = 0;
    _bestHeaderWork = nil;
    self.lastVerifiedAdvance = 0;
    _inventoryDuringProbe = nil;
    _inventoryToVerify = nil;
    _waitingForNormalHeaders = NO;
    self.status = BTPeerStatusConnecting;
    self.pingTime = DBL_MAX;
    self.msgHeader = [NSMutableData data];
    self.msgPayload = [NSMutableData data];
    _readDeferred = NO;
    self.outputBuffer = [NSMutableData data];
    self.knownTxHashes = [NSMutableOrderedSet orderedSet];
    self.currentBlock = nil;
    self.currentTxHashes = nil;
    self.currentBlockHashes = [NSMutableOrderedSet orderedSet];
    self.requestedBlockHashes = [NSCountedSet set];
    self.needToRequestDependencyDict = [NSMutableDictionary new];
    self.invBlockHashes = [NSMutableArray new];
    _synchronising = NO;

    NSString *label = [NSString stringWithFormat:@"net.bither.peer.%@:%d", self.host, self.peerPort];
    _bloomFilterSent = NO;
    // use a private serial queue for processing socket io
    dispatch_async(dispatch_queue_create(label.UTF8String, NULL), ^{
        if (self->_restoreShouldContinue && !self->_restoreShouldContinue()) {
            [self disconnectPeer];
            return;
        }
        CFReadStreamRef readStream = NULL;
        CFWriteStreamRef writeStream = NULL;

        DDLogDebug(@"%@:%u connecting", self.host, self.peerPort);

        CFStreamCreatePairWithSocketToHost(NULL, (__bridge CFStringRef) self.host, self.peerPort, &readStream, &writeStream);
        self.inputStream = CFBridgingRelease(readStream);
        self.outputStream = CFBridgingRelease(writeStream);
        self.inputStream.delegate = self.outputStream.delegate = self;

        self.runLoop = [NSRunLoop currentRunLoop];
        if (self.status != BTPeerStatusConnecting) return; // stopped before the socket queue ran
        [self.inputStream scheduleInRunLoop:self.runLoop forMode:NSRunLoopCommonModes];
        [self.outputStream scheduleInRunLoop:self.runLoop forMode:NSRunLoopCommonModes];

        [self checkTimeOut];

        [self.inputStream open];
        [self.outputStream open];

        [self sendVersionMessage];
        [self.runLoop run]; // this doesn't return until the runloop is stopped
    });
}

- (void)disconnectPeer {
    [self disconnectWithError:nil];
}

- (void)disconnectForDownloadSwitch {
    if (self.status != BTPeerStatusConnected) return;
    self.closedForDownloadSwitch = YES;
    [self disconnectPeer];
}

- (void)disconnectForFailure {
    // Protocol rejections and remote EOF can have the same nil error as a local close.
    if ([self canExchangeMessages]) self.connectionFailed = YES;
    [self disconnectPeer];
}

- (void)disconnectWithError:(NSError *)error {
    [self disconnectWithError:error streamEnded:NO];
}

- (void)disconnectWithError:(NSError *)error streamEnded:(BOOL)streamEnded {
    if ((error || streamEnded) && [self canExchangeMessages]) {
        // A verified connection can drop during a network change. A failed handshake,
        // protocol rejection or wallet timeout still retires the address.
        BOOL interrupted = !error || ([error.domain isEqual:NSPOSIXErrorDomain] &&
                (error.code == ECONNRESET || error.code == ECONNABORTED || error.code == EPIPE ||
                 error.code == ENETDOWN || error.code == ENETRESET || error.code == ENETUNREACH ||
                 error.code == EHOSTDOWN || error.code == EHOSTUNREACH || error.code == ENOTCONN)) ||
                ([error.domain isEqual:NSURLErrorDomain] &&
                 (error.code == NSURLErrorNetworkConnectionLost || error.code == NSURLErrorNotConnectedToInternet));
        if (self.status == BTPeerStatusConnected && interrupted) {
            self.connectionInterrupted = YES;
        } else {
            self.connectionFailed = YES;
        }
    }
    DDLogWarn(@"%@:%d disconnected%@%@", self.host, self.peerPort, error ? @", " : @"", error ?: @"");
    [NSObject cancelPreviousPerformRequestsWithTarget:self]; // cancel connect timeout

    self.status = BTPeerStatusDisconnected;

    if (_restoreCompletion) {
        void (^completion)(BOOL) = _restoreCompletion;
        _restoreCompletion = nil;
        _restoreShouldContinue = nil;
        _restoredTip = nil;
        completion(_restoredTipVerified);
    }
    if (!self.runLoop) return;

    // can't use dispatch_async here because the runloop blocks the queue, so schedule on the runloop instead
    CFRunLoopPerformBlock([self.runLoop getCFRunLoop], kCFRunLoopCommonModes, ^{
        [self.inputStream close];
        [self.outputStream close];

        [self.inputStream removeFromRunLoop:self.runLoop forMode:NSRunLoopCommonModes];
        [self.outputStream removeFromRunLoop:self.runLoop forMode:NSRunLoopCommonModes];

        self->_buildingHeaders = nil;
        self->_baseHeaders = nil;
        self->_locatorHeights = nil;
        self->_buildingHistory = nil;
        CFRunLoopStop([self.runLoop getCFRunLoop]);

        self.gotVerAck = self.sentVerAck = NO;
        self.status = BTPeerStatusDisconnected;
        [self.delegate peer:self disconnectedWithError:error];
    });
    CFRunLoopWakeUp([self.runLoop getCFRunLoop]);
}

- (void)error:(NSString *)message, ... {
    [self disconnectWithError:[NSError errorWithDomain:@"bitheri"
                                                  code:ERR_PEER_DISCONNECT_CODE
                                              userInfo:@{NSLocalizedDescriptionKey :
                                                             @"error nodes"}]];
}

// A missing advertisement is neither high nor low. Never filter wallet transactions by it.
- (BOOL)isHighFeeRelay {
    return self.feeFilter >= HIGH_FEE_FILTER;
}

- (BOOL)isLowFeeRelay {
    int64_t rate = self.feeFilter;
    return rate >= 0 && rate < HIGH_FEE_FILTER;
}

- (BOOL)lacksBloomSupport {
    return !self.customPeer && self.version >= 70011 && !(self.peerServices & NODE_BLOOM);
}

- (BOOL)isIdleForReplacement {
    return [self isIdleForReplacementWithRelayNotification:NO];
}

- (void)relayStateChanged {
    if (self.status != BTPeerStatusConnected) return;
    id<BTPeerDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(peerRelayStateChanged:)]) [delegate peerRelayStateChanged:self];
}

// Check and arm under the same lock so the last response can't be missed.
- (BOOL)isIdleForReplacementWithRelayNotification:(BOOL)notify {
    @synchronized (self) {
        if (self.status != BTPeerStatusConnected || self.synchronising || self.checkingMainnetHeaders ||
            self.announcedHeight || _bulkInventory.count || self.pendingBlockData) return NO;
        NSTimeInterval delay = _relayTxDeadline - NSDate.timeIntervalSinceReferenceDate;
        if (delay <= 0 || (_pendingRelayTxHashes && !_pendingRelayTxHashes.count)) return YES;
        if (!notify || _relayIdleCheck) return NO;
        // A silent peer also becomes replaceable when its request times out.
        NSObject *check = _relayIdleCheck = [NSObject new];
        __weak BTPeer *weakPeer = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            BTPeer *peer = weakPeer;
            if (!peer) return;
            @synchronized (peer) {
                if (peer->_relayIdleCheck != check) return;
                peer->_relayIdleCheck = nil;
            }
            [peer relayStateChanged];
        });
        return NO;
    }
}

- (void)finishRelayRequest:(NSData *)hash {
    @synchronized (self) {
        if (![_pendingRelayTxHashes containsObject:hash]) return;
        [_pendingRelayTxHashes removeObject:hash];
        if (!_relayIdleCheck || _pendingRelayTxHashes.count) return;
        _relayIdleCheck = nil;
    }
    [self relayStateChanged];
}

- (void)didConnect {
    if (self.status != BTPeerStatusConnecting || !self.sentVerAck || !self.gotVerAck) return;

    if (self.feeProbe) {
        if (self.isHighFeeRelay) {
            [self disconnectPeer];
            return;
        }
        if (self.feeFilter < 0) {
            // Enable relay after relay=0 without revealing wallet data. Keep the handshake timeout.
            BTBloomFilter *empty = [[BTBloomFilter alloc] initWithFalsePositiveRate:0.001
                    forElementCount:1 tweak:0 flags:BLOOM_UPDATE_NONE];
            [self sendMessage:empty.data type:MSG_FILTERLOAD];
            return;
        }
    }

#if !BITCOIN_TESTNET
    if (!self.checkingMainnetHeaders) {
        self.checkingMainnetHeaders = YES;
        if (!_restoredTip) {
            _probeCheckpoint = BTBlockChain.instance.spvCheckpoint;
            _headerCache = cacheForCheckpoint(_probeCheckpoint);
        }
        if (_probeCheckpoint.blockPrev.length != 32 || _probeCheckpoint.blockHash.length != 32) {
            [self disconnectPeer];
            return;
        }
        if (_restoredTip && _restoredTip.blockNo < _probeCheckpoint.blockNo) {
            [self prepareHistoricalProbeFrom:_restoredTip];
        }
        [self startHeaderTimeout];
        [self beginHeaderProbe];
    }
#else
    [self finishHandshake];
#endif
}

- (NSTimeInterval)headerTime {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / (double)NSEC_PER_SEC;
}

// A stalled refresh retires this connection, not the saved endpoint. Reuse the
// manager's cooldown and failover for interrupted, previously verified peers.
- (void)headerCheckStalled {
    if (!self.checkingMainnetHeaders || self.status == BTPeerStatusDisconnected) return;
    if (self.status == BTPeerStatusConnected) {
        self.connectionInterrupted = YES;
        [self disconnectPeer];
    } else {
        [self disconnectWithError:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_TIMEOUT_CODE
                                                 userInfo:@{NSLocalizedDescriptionKey: @"mainnet headers timeout"}]];
    }
}

- (void)armHeaderTimeout:(NSTimeInterval)delay {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [self performSelector:@selector(headerCheckStalled) withObject:nil afterDelay:delay];
}

// One window per handshake or refresh, including empty retries and follow-up probes.
- (void)startHeaderTimeout {
    _headerWindowStart = _headerProgressTime = self.headerTime;
    _proofAdvanced = NO;
    _highestHeader = 0;
    _headersInWindow = 0;
    [self armHeaderTimeout:PROTOCOL_TIMEOUT];
}

- (BOOL)checkHeaderProgressAtHeight:(uint32_t)height count:(uint32_t)count {
    NSTimeInterval now = self.headerTime;
    NSTimeInterval remaining = HEADER_CHECK_WINDOW - (now - _headerWindowStart);
    // The run loop can deliver a late response before its timer fires.
    if (remaining <= 0 || now - _headerProgressTime >= PROTOCOL_TIMEOUT) {
        [self headerCheckStalled];
        return NO;
    }
    if (count && height > _highestHeader) {
        // Count only newly verified heights, never a cached prefix or replay.
        _headersInWindow += MIN(count, height - _highestHeader);
        _highestHeader = height;
        _headerProgressTime = now;
        if (_headersInWindow >= MAX_HEADERS_PER_MESSAGE) {
            _headerWindowStart = now;
            _headersInWindow = 0;
            remaining = HEADER_CHECK_WINDOW;
        }
        [self armHeaderTimeout:MIN(remaining, PROTOCOL_TIMEOUT)];
    }
    return YES;
}

// Store only the wallet tip and the cumulative work at a retained difficulty
// boundary. The tip hash authenticates the contiguous SQLite suffix.
- (NSData *)resumeRecordForBlock:(BTBlock *)block {
    BTHeaderChain *records = self.verifiedHeaders;
    BTVerifiedHeader tip, anchor;
    if (!_probeCheckpoint || !block.isMain || block.blockNo < _probeCheckpoint.blockNo ||
        !getVerifiedHeader(records, block.blockNo, &tip) || block.blockHash.length != 32 ||
        memcmp(tip.hash, block.blockHash.bytes, 32) ||
        !getVerifiedHeader(records, resumeStart(block.blockNo, _probeCheckpoint.blockNo), &anchor)) return nil;
    NSMutableData *record = [NSMutableData data];
    [record appendUInt32:block.blockNo];
    [record appendData:block.blockHash];
    [record appendBytes:anchor.work length:32];
    [record appendData:resumeChecksum(record, _probeCheckpoint)];
    return record;
}

+ (BTHeaderChain *)restoreHeaders:(NSData *)record provider:(BTBlockProvider *)provider {
    BTBlock *checkpoint = BTBlockChain.instance.spvCheckpoint;
    if (!checkpoint || record.length != 100 || ![resumeChecksum([record subdataWithRange:NSMakeRange(0, 68)], checkpoint)
                                  isEqual:[record subdataWithRange:NSMakeRange(68, 32)]]) return nil;
    uint32_t height = [record UInt32AtOffset:0];
    if (height < checkpoint.blockNo || height >= INT32_MAX) return nil;
    uint32_t start = resumeStart(height, checkpoint.blockNo);
    NSData *hash = [record subdataWithRange:NSMakeRange(4, 32)];
    NSArray *blocks = [provider getBlocksWithLimit:height - start + 1];
    if (blocks.count != height - start + 1) return nil;
    NSData *work = [record subdataWithRange:NSMakeRange(36, 32)];
    BTHeaderBuilder *builder = [[BTHeaderBuilder alloc] initWithCache:cacheForCheckpoint(checkpoint)];
    BTBlock *previous = nil;
    uint32_t periodTime = 0, expected = start;
    for (BTBlock *block in blocks.reverseObjectEnumerator) @autoreleasepool {
        if (!block.isMain || block.blockNo != expected++ || block.blockPrev.length != 32 ||
            block.blockRoot.length != 32 || ![block.toDataWithHash.SHA256_2 isEqual:block.blockHash] ||
            !block.valid) return nil;
        if (previous) {
            if (![block verifyDifficultyFromPreviousBlock:previous andTransitionTime:periodTime]) return nil;
            work = [block chainWorkAfter:work];
        } else if (start == checkpoint.blockNo &&
                   (![block.blockHash isEqual:checkpoint.blockHash] ||
                    ![work isEqual:[block chainWorkAfter:nil]])) return nil;
        if (work.length != 32) return nil;
        if (block.blockNo % BLOCK_DIFFICULTY_INTERVAL == 0) periodTime = block.blockTime;
        [builder appendBlock:block work:work];
        previous = block;
    }
    return [previous.blockHash isEqual:hash] ? builder.snapshot : nil;
}

+ (void)restoreMainnetHeaders {
#if !BITCOIN_TESTNET
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *record = [NSUserDefaults.standardUserDefaults dataForKey:resumeKey];
        if (!record) return;
        BTHeaderCache *cache = cacheForCheckpoint(BTBlockChain.instance.spvCheckpoint);
        BTHeaderChain *proof = [self restoreHeaders:record provider:BTBlockProvider.instance];
        @synchronized ([BTPeer class]) {
            if (!cache.headers) cache.headers = proof;
        }
    });
#endif
}

- (void)saveVerifiedBlock:(BTBlock *)block {
#if !BITCOIN_TESTNET
    NSData *record = [self resumeRecordForBlock:block];
    if (record && ![record isEqual:[NSUserDefaults.standardUserDefaults dataForKey:resumeKey]]) {
        [NSUserDefaults.standardUserDefaults setObject:record forKey:resumeKey];
    }
#endif
}

- (void)beginHeaderProbe {
    _waitingForNormalHeaders = NO;
    if (_historyTipHash) {
        [self sendHeadersRequest:@[_historyTipHash] stop:_historyStopHash];
        return;
    }
    _verifiedTip = nil;
    _buildingHeaders = nil;
    @synchronized ([BTPeer class]) {
        _baseHeaders = self.verifiedHeaders ?: _headerCache.headers;
    }
    [self sendHeaderProbeRetry:NO];
}

- (void)sendHeaderProbeRetry:(BOOL)retry {
    _retriedEmptyProbe = retry;
    NSMutableArray *locators = [NSMutableArray array];
    NSMutableDictionary *heights = [NSMutableDictionary dictionary];
    // Re-request at least one header, even when the peer and the cache have the same tip.
    NSInteger count = headerCount(_baseHeaders);
    NSInteger start = count - 2;
    if (retry) {
        // A lagging peer may have matched its own tip. Replay at least that header.
        int64_t peerHeight = self.status == BTPeerStatusConnecting ? _advertisedHeight : self.versionLastBlock;
        start = MIN(start - 1, peerHeight - firstHeight(_baseHeaders) - 1);
    }
    NSInteger step = 1;
    for (NSInteger i = start; i >= 0; i -= step) {
        uint32_t height = firstHeight(_baseHeaders) + (uint32_t)i;
        BTVerifiedHeader record;
        getVerifiedHeader(_baseHeaders, height, &record);
        NSData *hash = [NSData dataWithBytes:record.hash length:32];
        [locators addObject:hash];
        heights[hash] = @(height);
        if (locators.count >= 10) step *= 2;
    }
    _locatorHeights = heights;
    [locators addObject:_probeCheckpoint.blockPrev];
    [self sendHeadersRequest:locators stop:nil];
}

- (void)prepareHistoricalProbeFrom:(BTBlock *)ancestor {
    _historyStartHeight = _historyHeight = ancestor.blockNo;
    // A previously authenticated interval boundary can end the next proof.
    uint32_t interval = BLOCK_DIFFICULTY_INTERVAL;
    uint32_t boundary = (_historyHeight / interval + 2) * interval;
    NSData *anchor = [self historicalHashAtHeight:boundary];
    _historyStopHeight = anchor ? boundary : _probeCheckpoint.blockNo;
    _historyStopHash = anchor ?: _probeCheckpoint.blockHash;
    _historyTipHash = ancestor.blockHash;
    _buildingHistory = [NSMutableDictionary dictionary];
    [self.verifiedHistory enumerateKeysAndObjectsUsingBlock:^(NSNumber *height, NSData *hash, BOOL *stop) {
        if (height.unsignedIntValue % interval == 0) self->_buildingHistory[height] = hash;
    }];
    _buildingHistory[@(_historyHeight)] = _historyTipHash;
}

- (void)refreshMainnetHeadersAfterHeight:(uint32_t)height {
    [self refreshMainnetHeadersAfterHeight:height fromHistoricalAncestor:nil];
}

- (void)recheckAnnouncedBlockAfterHeight:(uint32_t)height {
    [self refreshMainnetHeadersAfterHeight:height fromHistoricalAncestor:nil fromRelay:YES];
}

- (void)refreshMainnetHeadersAfterHeight:(uint32_t)height fromHistoricalAncestor:(BTBlock *)ancestor {
    [self refreshMainnetHeadersAfterHeight:height fromHistoricalAncestor:ancestor fromRelay:NO];
}

- (void)refreshMainnetHeadersAfterHeight:(uint32_t)height fromHistoricalAncestor:(BTBlock *)ancestor fromRelay:(BOOL)fromRelay {
#if !BITCOIN_TESTNET
    @synchronized (self) {
        if (self.checkingMainnetHeaders || self.status != BTPeerStatusConnected || !self.runLoop) return;
        self.announcedHeight = MAX(self.announcedHeight, height + 1);
        if (fromRelay) _relayChecksSinceProgress++;
        self.checkingMainnetHeaders = YES;
    }
    CFRunLoopPerformBlock(self.runLoop.getCFRunLoop, kCFRunLoopCommonModes, ^{
        if (self.status != BTPeerStatusConnected) return;
        if (ancestor) [self prepareHistoricalProbeFrom:ancestor];
        @synchronized (self) {
            // Historical getblocks pages will be replayed from the retained ancestor.
            if (!ancestor && height >= _probeCheckpoint.blockNo && _bulkInventory.count) {
                if (!_inventoryDuringProbe) _inventoryDuringProbe = [NSMutableSet set];
                [_inventoryDuringProbe unionSet:_bulkInventory];
            }
            _bulkInventory = nil;
        }
        self.currentBlock = nil;
        // Keep outstanding matches so their trailing tx messages can be discarded.
        [self.currentBlockHashes removeAllObjects];
        [self.requestedBlockHashes removeAllObjects];
        self.pendingBlockData = NO;
        [self.invBlockHashes removeAllObjects];
        self.synchronising = NO;
        // getheaders replies have no request id. Drain ordinary requests before issuing the probe.
        _waitingForNormalHeaders = _normalHeaderRequests > 0;
        [self startHeaderTimeout];
        if (!_waitingForNormalHeaders) [self beginHeaderProbe];
    });
    CFRunLoopWakeUp(self.runLoop.getCFRunLoop);
#endif
}

// Only a chain of header hashes ending at the SPV checkpoint authenticates a historical fork.
- (void)acceptHistoricalHeaders:(NSData *)message throughHeight:(uint32_t)stopHeight hash:(NSData *)stopHash {
    NSUInteger prefix = 0;
    uint64_t count = [message varIntAtOffset:0 length:&prefix];
    if (!count || count > MAX_HEADERS_PER_MESSAGE || _historyHeight >= stopHeight || count > stopHeight - _historyHeight ||
        message.length != prefix + 81 * count) {
        [self disconnectForFailure];
        return;
    }
    for (NSUInteger offset = prefix; offset < message.length; offset += 81) @autoreleasepool {
        if ([message UInt8AtOffset:offset + 80] || ![[message hashAtOffset:offset + 4] isEqual:_historyTipHash]) {
            [self disconnectForFailure];
            return;
        }
        _historyTipHash = [message subdataWithRange:NSMakeRange(offset, 80)].SHA256_2;
        _historyHeight++;
        // Keep one replay window plus sparse anchors, even when restoring years of history.
        if (_historyHeight - _historyStartHeight <= BLOCK_DIFFICULTY_INTERVAL || _historyHeight % BLOCK_DIFFICULTY_INTERVAL == 0)
            _buildingHistory[@(_historyHeight)] = _historyTipHash;
    }
    if (![self checkHeaderProgressAtHeight:_historyHeight count:(uint32_t)count]) return;
    if (_historyHeight < stopHeight) {
        [self sendHeadersRequest:@[_historyTipHash] stop:stopHash];
        return;
    }
    if (![_historyTipHash isEqual:stopHash]) {
        [self disconnectForFailure];
        return;
    }
    if (_restoreCompletion) {
        _restoredTipVerified = YES; // The linked headers from the restored tip ended at the SPV checkpoint hash.
        [self disconnectPeer];
        return;
    }
    if (![self.verifiedHistory isEqualToDictionary:_buildingHistory]) _proofAdvanced = YES;
    self.verifiedHistory = _buildingHistory;
    _buildingHistory = nil;
    _historyTipHash = nil;
    [self beginHeaderProbe]; // Refresh the live tip before resuming wallet synchronization.
}

- (NSData *)historicalHashAtHeight:(uint32_t)height {
    if (_probeCheckpoint && height == _probeCheckpoint.blockNo - 1) return _probeCheckpoint.blockPrev;
    return self.verifiedHistory[@(height)];
}

- (BOOL)startProofAfter:(NSData *)parentHash {
    _buildingHeaders = [[BTHeaderBuilder alloc] initWithCache:_headerCache];
    NSNumber *common = _locatorHeights[parentHash];
    if (common) {
        uint32_t height = common.unsignedIntValue;
        BTVerifiedHeader record, period;
        if (!getVerifiedHeader(_baseHeaders, height, &record) ||
            !getVerifiedHeader(_baseHeaders, height - height % BLOCK_DIFFICULTY_INTERVAL, &period)) return NO;
        [_buildingHeaders reusePrefix:_baseHeaders through:record];
        _periodStartTime = period.time;
        _verifiedTip = [[BTBlock alloc] initWithBlockNo:height blockHash:parentHash blockRoot:nil
                blockVer:0 blockBits:record.bits blockNonce:0 blockTime:record.time blockPrev:nil isMain:NO];
    }
    _baseHeaders = nil;
    _locatorHeights = nil;
    return YES;
}

// A failed first proof can also mean the API returned the wrong header at the right height.
- (void)rejectCheckpointAtHeight:(uint32_t)height {
    if (self.status == BTPeerStatusConnecting && !_restoreCompletion &&
        self.localChainTip.blockNo == _probeCheckpoint.blockNo) {
        _suggestedCheckpoint = [BTBlock blockWithMessage:_probeCheckpoint.toDataWithHash];
        _suggestedCheckpoint.blockNo = height;
        [self disconnectPeer]; // The local seed itself is in question.
    } else {
        [self disconnectForFailure];
    }
}

- (BOOL)appendMainnetHeader:(BTBlock *)header {
    if (!header.valid) {
        [self disconnectForFailure];
        return NO;
    }
    if (!_buildingHeaders && ![self startProofAfter:header.blockPrev]) {
        [self disconnectPeer]; // The cached prefix could not be restored.
        return NO;
    }
    if (!_verifiedTip) {
        if (![header.blockHash isEqual:_probeCheckpoint.blockHash]) {
            [self rejectCheckpointAtHeight:_probeCheckpoint.blockNo];
            return NO;
        }
        header.blockNo = _probeCheckpoint.blockNo;
    } else {
        header.blockNo = _verifiedTip.blockNo + 1;
        if (![header verifyDifficultyFromPreviousBlock:_verifiedTip andTransitionTime:_periodStartTime]) {
            [self rejectCheckpointAtHeight:_probeCheckpoint.blockNo];
            return NO;
        }
    }
    NSData *work = [header chainWorkAfter:_buildingHeaders.lastWork];
    if (work.length != 32) {
        [self disconnectForFailure];
        return NO;
    }
    [_buildingHeaders appendBlock:header work:work];
    if (header.blockNo % BLOCK_DIFFICULTY_INTERVAL == 0) _periodStartTime = header.blockTime;
    _verifiedTip = header;
    [_inventoryDuringProbe removeObject:header.blockHash];
    [_inventoryToVerify removeObject:header.blockHash];
    return YES;
}

- (void)removeVerifiedAnnouncements {
    // The common one-block announcement needs no per-header allocations.
    NSData *single = _inventoryDuringProbe.count == 1 && !_inventoryToVerify.count ? _inventoryDuringProbe.anyObject : nil;
    for (NSData *period in self.verifiedHeaders.reverseObjectEnumerator) {
        if (!_inventoryDuringProbe.count && !_inventoryToVerify.count) break;
        const BTVerifiedHeader *records = period.bytes;
        for (NSUInteger i = 0; i < period.length / sizeof(*records); i++) @autoreleasepool {
            if (single && (single.length != 32 || memcmp(single.bytes, records[i].hash, 32))) continue;
            NSData *hash = single ?: [NSData dataWithBytes:records[i].hash length:32];
            [_inventoryDuringProbe removeObject:hash];
            [_inventoryToVerify removeObject:hash];
            if (!_inventoryDuringProbe.count && !_inventoryToVerify.count) break;
        }
    }
}

- (void)resetRelayChecks {
    @synchronized (self) { _relayChecksSinceProgress = 0; }
}

- (void)acceptMainnetHeaders:(NSData *)message {
    NSUInteger prefix = 0;
    uint64_t count = [message varIntAtOffset:0 length:&prefix];
    if (!message.length || count > MAX_HEADERS_PER_MESSAGE || message.length != prefix + count * 81) {
        [self disconnectForFailure];
        return;
    }
    for (NSUInteger offset = prefix; offset < message.length; offset += 81) @autoreleasepool {
        BTBlock *header = [BTBlock blockWithMessage:[message subdataWithRange:NSMakeRange(offset, 80)]];
        if ([message UInt8AtOffset:offset + 80] != 0) {
            [self disconnectForFailure];
            return;
        }
        if (![self appendMainnetHeader:header]) return;
    }
    if (![self checkHeaderProgressAtHeight:_verifiedTip.blockNo count:(uint32_t)count]) return;
    if (!count && _locatorHeights.count && !_retriedEmptyProbe) {
        [self sendHeaderProbeRetry:YES];
        return;
    }
    BOOL initial = self.status == BTPeerStatusConnecting;
    BOOL belowClaim = initial && _verifiedTip.blockNo < _advertisedHeight;
    // Peer heights only trigger an API check. Never round a shortfall of one
    // or more blocks away when a peer has run out of headers.
    if (initial && !_restoreCompletion && _verifiedTip && _advertisedHeight &&
        ((!count && belowClaim) || (count < MAX_HEADERS_PER_MESSAGE && _verifiedTip.blockNo > _advertisedHeight)) &&
        self.localChainTip.blockNo == _probeCheckpoint.blockNo) {
        int64_t interval = BLOCK_DIFFICULTY_INTERVAL;
        int64_t height = (int64_t)_probeCheckpoint.blockNo + _advertisedHeight - _verifiedTip.blockNo;
        if (belowClaim && height % interval) height = _probeCheckpoint.blockNo;
        else height = (height + interval / 2) / interval * interval;
        if (height > 0 && height < BLOCK_UNKNOWN_HEIGHT && (belowClaim || height != _probeCheckpoint.blockNo)) {
            [self rejectCheckpointAtHeight:(uint32_t)height];
            return;
        }
    }
    if (!_verifiedTip || (!count && belowClaim)) {
        [self disconnectForFailure];
        return;
    }
    if (count == MAX_HEADERS_PER_MESSAGE || belowClaim) {
        [self sendHeadersRequest:@[_verifiedTip.blockHash] stop:nil];
        return;
    }
    // Returning to a previously proved tip after a shorter reply is not progress.
    NSData *work = _buildingHeaders.lastWork;
    if (work.length == 32 && (!_bestHeaderWork || memcmp(work.bytes, _bestHeaderWork.bytes, 32) > 0)) {
        _bestHeaderWork = work;
        _proofAdvanced = YES;
        [self resetRelayChecks];
    }
    self.verifiedHeaders = _buildingHeaders.snapshot;
    _buildingHeaders = nil;
    @synchronized ([BTPeer class]) {
        if (!self.feeProbe && compareHeaderWork(self.verifiedHeaders, _headerCache.headers) == NSOrderedDescending)
            _headerCache.headers = self.verifiedHeaders;
    }
    if ([self conflictsWithStrongerChain]) {
        [self disconnectPeer];
        return;
    }
    // Publish the new base and its offset together for displayLastBlock.
    @synchronized (self) {
        self.versionLastBlock = _verifiedTip.blockNo;
        self.incrementalBlockHeight = 0;
    }
    [self removeVerifiedAnnouncements];
    if (_inventoryToVerify.count) {
        [self disconnectForFailure]; // The fresh proof still does not cover the earlier announcement.
        return;
    }
    if (_inventoryDuringProbe.count) {
        _inventoryToVerify = _inventoryDuringProbe;
        _inventoryDuringProbe = nil;
        [self beginHeaderProbe];
        return;
    }
    _inventoryToVerify = nil;
    _inventoryDuringProbe = nil;
    BOOL stalled;
    @synchronized (self) { stalled = _relayChecksSinceProgress >= 2; }
    if (stalled) {
        [self headerCheckStalled];
        return;
    }
    // Publish progress only after the full refresh succeeds, before the wallet timer can resume.
    if (!initial && _proofAdvanced) self.lastVerifiedAdvance = NSDate.timeIntervalSinceReferenceDate;
    self.checkingMainnetHeaders = NO;
    if (initial) [self finishHandshake];
    else if (self.status == BTPeerStatusConnected) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self];
        [self.delegate peerConnected:self];
    }
}

- (void)awaitBlockAfterHeight:(uint32_t)height {
    @synchronized (self) {
        self.announcedHeight = MAX(self.announcedHeight, height + 1);
    }
}

- (void)clearPendingAnnouncement {
    @synchronized (self) {
        if (!self.checkingMainnetHeaders) self.announcedHeight = 0;
    }
}

- (BOOL)hasPendingBulkInventory {
    @synchronized (self) { return _bulkInventory.count != 0; }
}

- (void)recordAcceptedBlocks:(NSArray *)blocks atHeight:(uint32_t)height {
    @synchronized (self) {
        for (BTBlock *block in blocks) [_bulkInventory removeObject:block.blockHash];
    }
    [self recordAcceptedHeight:height];
}

- (void)recordAcceptedHeight:(uint32_t)height {
    @synchronized (self) {
        uint32_t base = self.versionLastBlock;
        self.incrementalBlockHeight = height > base ? height - base : 0;
        if (height >= self.announcedHeight) self.announcedHeight = 0;
        if (height >= base && _bulkInventory.count)
            [self recheckAnnouncedBlockAfterHeight:height];
    }
}

- (NSData *)verifiedTipHash {
    NSData *records = self.verifiedHeaders.lastObject;
    if (!records.length) return nil;
    return [records subdataWithRange:NSMakeRange(records.length - sizeof(BTVerifiedHeader), 32)];
}

+ (uint32_t)verifiedTransitionTimeForBlock:(BTBlock *)block checkpoint:(BTBlock *)checkpoint {
    // Read the immutable proof without switching caches or starting another probe.
    BTHeaderChain *headers;
    @synchronized ([BTPeer class]) {
        if (mainnetCache.height != checkpoint.blockNo ||
            ![mainnetCache.checkpointHash isEqual:checkpoint.blockHash]) return 0;
        headers = mainnetCache.headers;
    }
    BTVerifiedHeader target, start;
    uint32_t height = block.blockNo;
    if (height < BLOCK_DIFFICULTY_INTERVAL || height % BLOCK_DIFFICULTY_INTERVAL ||
        !getVerifiedHeader(headers, height, &target) || block.blockHash.length != 32 ||
        memcmp(target.hash, block.blockHash.bytes, 32) || block.blockRoot.length != 32 ||
        block.blockPrev.length != 32 || ![block.toDataWithHash.SHA256_2 isEqual:block.blockHash] ||
        !getVerifiedHeader(headers, height - BLOCK_DIFFICULTY_INTERVAL, &start)) return 0;
    return start.time;
}

- (NSData *)verifiedWorkAtHeight:(uint32_t)height {
    BTVerifiedHeader record;
    if (!getVerifiedHeader(self.verifiedHeaders, height, &record)) return nil;
    return [NSData dataWithBytes:record.work length:32];
}

- (NSComparisonResult)compareChainWork:(BTPeer *)peer {
#if BITCOIN_TESTNET
    return [@(self.versionLastBlock) compare:@(peer.versionLastBlock)];
#else
    return compareHeaderWork(self.verifiedHeaders, peer.verifiedHeaders);
#endif
}

- (BOOL)agreesWithCachedTip:(BTBlock *)block {
    BTVerifiedHeader local, remote;
    @synchronized ([BTPeer class]) {
        return block.isMain && block.blockHash.length == 32 &&
               getVerifiedHeader(_headerCache.headers, block.blockNo, &local) &&
               memcmp(local.hash, block.blockHash.bytes, 32) == 0 &&
               getVerifiedHeader(_headerCache.headers, self.versionLastBlock, &remote) &&
               [self matchesVerifiedHash:[NSData dataWithBytes:remote.hash length:32] atHeight:self.versionLastBlock];
    }
}

- (BOOL)hasBestVerifiedWork {
    BTHeaderChain *headers = self.verifiedHeaders;
    @synchronized ([BTPeer class]) {
        return headers.count && compareHeaderWork(headers, _headerCache.headers) == NSOrderedSame;
    }
}

- (BOOL)conflictsWithStrongerChain {
    // A handshake that overlapped initial height correction belongs to the old checkpoint.
    if (self.delegate && _probeCheckpoint && _probeCheckpoint != BTBlockChain.instance.spvCheckpoint) return YES;
    BTHeaderChain *headers = self.verifiedHeaders, *best;
    @synchronized ([BTPeer class]) {
        best = _headerCache.headers;
    }
    if (!headers.count || headers == best || compareHeaderWork(headers, best) != NSOrderedAscending) return NO;
    // The hash at the last shared height commits to the entire prefix. A lagging peer can still agree.
    BTVerifiedHeader a, b;
    uint32_t overlap = MIN(firstHeight(headers) + (uint32_t)headerCount(headers),
                           firstHeight(best) + (uint32_t)headerCount(best)) - 1;
    return !getVerifiedHeader(headers, overlap, &a) || !getVerifiedHeader(best, overlap, &b) ||
           memcmp(a.hash, b.hash, 32) != 0;
}

- (BOOL)matchesVerifiedHash:(NSData *)hash atHeight:(uint32_t)height {
    BTVerifiedHeader record;
    if (!getVerifiedHeader(self.verifiedHeaders, height, &record)) return NO;
    return hash.length == 32 && memcmp(hash.bytes, record.hash, 32) == 0;
}

- (void)finishHandshake {
    if (self.status != BTPeerStatusConnecting) return;
    if (_restoreCompletion) {
        BTVerifiedHeader best;
        @synchronized ([BTPeer class]) {
            _restoredTipVerified = [self matchesVerifiedHash:_restoredTip.blockHash atHeight:_restoredTip.blockNo] &&
                    getVerifiedHeader(_headerCache.headers, _restoredTip.blockNo, &best) &&
                    memcmp(best.hash, _restoredTip.blockHash.bytes, sizeof(best.hash)) == 0;
        }
        [self disconnectPeer];
        return;
    }
    DDLogDebug(@"%@:%d handshake completed lastblock:%d", self.host, self.peerPort, self.versionLastBlock);
    [NSObject cancelPreviousPerformRequestsWithTarget:self]; // cancel pending handshake timeout
    self.status = BTPeerStatusConnected;
    if (self.status == BTPeerStatusConnected) [self.delegate peerConnected:self];
}

- (BTBlock *)localChainTip {
    return [BTBlockChain instance].lastBlock;
}

- (BOOL)synchronising {
    return _synchronising;
}

- (void)setSynchronising:(BOOL)synchronising {
    if (synchronising && !_synchronising) {
        _syncStartBlockNo = self.localChainTip.blockNo;
        _syncStartPeerBlockNo = self.displayLastBlock;
        _synchronisingBlockCount = 0;
        self.syncBlocks = [NSMutableArray new];
        self.syncBlockHashes = [NSMutableArray new];

        _synchronising = synchronising;
    } else if (!synchronising && _synchronising) {
        [self recordAcceptedHeight:self.localChainTip.blockNo];
        _synchronisingBlockCount = 0;

        _synchronising = synchronising;
    }
}

#pragma mark - send

- (BOOL)canExchangeMessages {
    // A restore probe has no delegate. Its snapshot also guards queued and partial writes.
    if (_restoreShouldContinue && !_restoreShouldContinue()) return NO;
    id<BTPeerDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(peerSessionStopped)] && [delegate peerSessionStopped]) return NO;
    return self.status != BTPeerStatusDisconnected;
}

- (void)flushOutput {
    while (self.outputBuffer.length && self.outputStream.hasSpaceAvailable) {
        // A partially written frame can be retried by a later stream event.
        if (![self canExchangeMessages]) {
            self.outputBuffer.length = 0;
            return;
        }
        NSInteger written = [self.outputStream write:self.outputBuffer.bytes maxLength:self.outputBuffer.length];
        // A stream can report space and still make no progress. Yield to the next
        // stream event so disconnects and timeouts on this run loop can run.
        if (written == 0) return;
        if (written < 0) {
            [self disconnectWithError:self.outputStream.streamError streamEnded:YES];
            return;
        }
        [self.outputBuffer replaceBytesInRange:NSMakeRange(0, written) withBytes:NULL length:0];
    }
}

- (void)sendMessage:(NSData *)message type:(NSString *)type {
    if (self.status != BTPeerStatusConnected && ![type isEqual:MSG_VERSION] &&
        ![type isEqual:MSG_VERACK] && ![type isEqual:MSG_GETHEADERS] && ![type isEqual:MSG_PONG] &&
        !(self.feeProbe && self.status == BTPeerStatusConnecting && [type isEqual:MSG_FILTERLOAD])) return;
    if (message.length > MAX_MSG_LENGTH) {
        DDLogWarn(@"%@:%d failed to send %@, length %d is too long", self.host, self.peerPort, type, (int) message.length);
#if DEBUG
        abort();
#endif
        return;
    }

    if (!self.runLoop) return;

    CFRunLoopPerformBlock([self.runLoop getCFRunLoop], kCFRunLoopCommonModes, ^{
        if (![self canExchangeMessages]) return;
        DDLogDebug(@"%@:%d sending %@", self.host, self.peerPort, type);

        [self.outputBuffer appendMessage:message type:type];

        [self flushOutput];
    });
    CFRunLoopWakeUp([self.runLoop getCFRunLoop]);
}

- (void)sendVersionMessage {
    NSMutableData *msg = [NSMutableData data];

    [msg appendUInt32:PROTOCOL_VERSION]; // version
    [msg appendUInt64:ENABLED_SERVICES]; // services
    [msg appendUInt64:(uint64_t) ([NSDate timeIntervalSinceReferenceDate] + NSTimeIntervalSince1970)]; // timestamp
    [msg appendNetAddress:self.peerAddress port:self.peerPort services:self.peerServices]; // address of remote peer
    [msg appendNetAddress:LOCAL_HOST port:BITCOIN_STANDARD_PORT services:ENABLED_SERVICES]; // address of local peer
    self.localNonce = (((uint64_t) mrand48() << 32) | (uint32_t) mrand48()); // random nonce
    [msg appendUInt64:self.localNonce];
    [msg appendString:USERAGENT]; // user agent
    [msg appendUInt32:0]; // last block received
    [msg appendUInt8:0]; // relay transactions (no for SPV bloom filter mode)

    self.startTime = [NSDate timeIntervalSinceReferenceDate];
    [self sendMessage:msg type:MSG_VERSION];
}

- (void)sendVerAckMessage {
    [self sendMessage:[NSData data] type:MSG_VERACK];
    self.sentVerAck = YES;
    [self didConnect];
}

- (void)sendFilterLoadMessage:(NSData *)filter {
    if (self.status != BTPeerStatusConnected) return;
    self.filterBlockCount = 0;
    [self sendMessage:filter type:MSG_FILTERLOAD];
    _bloomFilterSent = YES;
}

- (void)refreshBloomFilterAndMempool:(NSData *)filter {
    if (self.status != BTPeerStatusConnected || !filter.length) return;
    // Transactions seen before the wallet added addresses may now match.
    @synchronized (self.knownTxHashes) {
        [self.knownTxHashes removeAllObjects];
    }
    [self sendFilterLoadMessage:filter];
    [self sendMemPoolMessage];
}

- (void)sendMemPoolMessage {
    [self sendMessage:[NSData data] type:MSG_MEMPOOL];
}

- (void)sendAddrMessage {
    NSMutableData *msg = [NSMutableData data];

    //TODO: send peer addresses we know about
    [msg appendVarInt:0];
    [self sendMessage:msg type:MSG_ADDR];
}

// the standard blockchain download protocol works as follows (for SPV mode):
// - local peer sends getblocks
// - remote peer reponds with inv containing up to 500 block hashes
// - local peer sends getdata with the block hashes
// - remote peer responds with multiple merkleblock and tx messages
// - remote peer sends inv containg 1 hash, of the most recent block
// - local peer sends getdata with the most recent block hash
// - remote peer responds with merkleblock
// - if local peer can't connect the most recent block to the chain (because it started more than 500 blocks behind), go
//   back to first step and repeat until entire chain is downloaded
//
// we modify this sequence to improve sync performance and handle adding bip32 addresses to the bloom filter as needed:
// - local peer sends getheaders
// - remote peer responds with up to 2000 headers
// - the manager verifies and saves each wallet batch before requesting another
// - repeat until the local chain reaches the verified tip
// - local peer sends getblocks
// - remote peer responds with inv containing up to 500 block hashes
// - if there are 500, local peer immediately sends getblocks again, followed by getdata with the block hashes
// - remote peer responds with inv containing up to 500 block hashes, followed by multiple merkleblock and tx messages
// - previous two steps repeat until an inv with fewer than 500 block hashes is received
// - local peer sends just getdata for the final set of fewer than 500 block hashes
// - remote peer responds with multiple merkleblock and tx messages
// - if at any point tx messages consume enough wallet addresses to drop below the bip32 chain gap limit, more addresses
//   are generated and local peer sends filterload with an updated bloom filter
// - after filterload is sent, getdata is sent to refetch recent blocks that may contain new tx matching the filter

- (void)sendGetHeadersMessageWithLocators:(NSArray *)locators andHashStop:(NSData *)hashStop {
    if (!self.runLoop) return;
    CFRunLoopPerformBlock(self.runLoop.getCFRunLoop, kCFRunLoopCommonModes, ^{
        if (![self canExchangeMessages] || self.status != BTPeerStatusConnected ||
            self.checkingMainnetHeaders || self->_normalHeaderRequests) return;
        self->_normalHeaderRequests++;
        [self sendHeadersRequest:locators stop:hashStop];
    });
    CFRunLoopWakeUp(self.runLoop.getCFRunLoop);
}

- (void)sendHeadersRequest:(NSArray *)locators stop:(NSData *)hashStop {
    NSMutableData *msg = [NSMutableData data];

    [msg appendUInt32:PROTOCOL_VERSION];
    [msg appendVarInt:locators.count];

    for (NSData *hash in locators) {
        [msg appendData:hash];
    }

    [msg appendData:hashStop ?: ZERO_HASH];
    DDLogDebug(@"%@:%u calling get headers with locators: %@,%@", self.host, self.peerPort,
            [NSString hexWithHash:locators.firstObject], [NSString hexWithHash:locators.lastObject]);
    [self sendMessage:msg type:MSG_GETHEADERS];
}

- (void)sendGetBlocksMessageWithLocators:(NSArray *)locators andHashStop:(NSData *)hashStop {
    NSMutableData *msg = [NSMutableData data];

    [msg appendUInt32:PROTOCOL_VERSION];
    [msg appendVarInt:locators.count];

    for (NSData *hash in locators) {
        [msg appendData:hash];
    }

    [msg appendData:hashStop ?: ZERO_HASH];
    DDLogDebug(@"%@:%u calling get blocks with locators: %@,%@", self.host, self.peerPort,
            [NSString hexWithHash:locators.firstObject], [NSString hexWithHash:locators.lastObject]);
    [self sendMessage:msg type:MSG_GETBLOCKS];
}

- (void)sendInvMessageWithTxHash:(NSData *)txHash {
    NSMutableData *msg = [NSMutableData data];

    [msg appendVarInt:1];
    // BIP 144 reserves the witness flag for getdata. Announce the ordinary txid.
    [msg appendUInt32:tx];
    [msg appendData:txHash];
    [self sendMessage:msg type:MSG_INV];
    @synchronized (self.knownTxHashes) {
        [self.knownTxHashes addObject:txHash];
    }
}

- (void)sendGetDataMessageWithTxHashes:(NSArray *)txHashes andBlockHashes:(NSArray *)blockHashes {
    // limit total hash count to MAX_GETDATA_HASHES
    if (txHashes.count + blockHashes.count > MAX_GETDATA_HASHES) {
        DDLogWarn(@"%@:%d couldn't send get data, %u is too many items, max is %u", self.host, self.peerPort,
                (int) txHashes.count + (int) blockHashes.count, MAX_GETDATA_HASHES);
        return;
    }

    // Mark requests before sending. An unanswered request must not pin a peer forever.
    @synchronized (self) {
        if (self.status != BTPeerStatusConnected) return;
        if (blockHashes.count) self.pendingBlockData = YES;
        if (txHashes.count) {
            NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
            if (now >= _relayTxDeadline) _pendingRelayTxHashes = [NSMutableSet set];
            // Bound tracking across multiple inventories. On overflow wait for the timeout.
            if (_pendingRelayTxHashes.count + txHashes.count > MAX_GETDATA_HASHES) _pendingRelayTxHashes = nil;
            [_pendingRelayTxHashes addObjectsFromArray:txHashes];
            _relayTxDeadline = now + PROTOCOL_TIMEOUT;
        }
    }
    NSMutableData *msg = [NSMutableData data];

    [msg appendVarInt:txHashes.count + blockHashes.count];

    for (NSData *hash in txHashes) {
        [msg appendUInt32:[self isWitnessSupported] ? witness_tx : tx];
        [msg appendData:hash];
    }

    for (NSData *hash in blockHashes) {
        [msg appendUInt32:merkleblock];
        [msg appendData:hash];
    }

    [self.requestedBlockHashes addObjectsFromArray:blockHashes];

    if (self.filterBlockCount + blockHashes.count > BLOOMFILTER_UPDATE_BLOCK_INTERVAL) {
        DDLogDebug(@"%@:%d rebuilding bloom filter after %d blocks", self.host, self.peerPort, self.filterBlockCount);
        [self.delegate requestBloomFilterRecalculate];
        [self sendFilterLoadMessage:[self.delegate peerBloomFilter:self]];
    }

    self.filterBlockCount += (uint32_t) blockHashes.count;
    [self sendMessage:msg type:MSG_GETDATA];
}

- (void)sendGetAddrMessage {
    [self sendMessage:[NSData data] type:MSG_GETADDR];
}

- (void)sendPingMessage {
    NSMutableData *msg = [NSMutableData data];

    [msg appendUInt64:self.localNonce];
    self.startTime = [NSDate timeIntervalSinceReferenceDate];
    [self sendMessage:msg type:MSG_PING];
}

// refetch blocks starting from blockHash, useful for getting any additional transactions after a bloom filter update
- (void)refetchBlocksFrom:(NSData *)blockHash {
    CFRunLoopPerformBlock([self.runLoop getCFRunLoop], kCFRunLoopCommonModes, ^{
        NSUInteger i = [self.currentBlockHashes indexOfObject:blockHash];

        if (i != NSNotFound) {
            [self.currentBlockHashes removeObjectsInRange:NSMakeRange(0, i + 1)];
            DDLogDebug(@"%@:%d refetching %d blocks", self.host, self.peerPort, (int) self.currentBlockHashes.count);
            [self sendGetDataMessageWithTxHashes:@[] andBlockHashes:self.currentBlockHashes.array];
        }
    });
    CFRunLoopWakeUp([self.runLoop getCFRunLoop]);
}

#pragma mark - accept

- (void)acceptFeeFilterMessage:(NSData *)message {
    if (!self.sentVerAck || self.version < FEEFILTER_VERSION || message.length != sizeof(uint64_t)) return;
    uint64_t rate = [message UInt64AtOffset:0];
    if (rate > 2100000000000000ULL) return; // includes negative signed amounts

    BOOL wasHigh = self.isHighFeeRelay;
    self.feeFilter = (int64_t)rate;
    if (self.feeProbe) {
        [self didConnect];
    } else if (!wasHigh && self.isHighFeeRelay) {
        [self relayStateChanged];
    }
}

- (void)acceptMessage:(NSData *)message type:(NSString *)type {
    CFRunLoopPerformBlock([self.runLoop getCFRunLoop], kCFRunLoopCommonModes, ^{
        @try {
            [self processMessage:message type:type];
        } @catch (NSException *exception) {
            DDLogWarn(@"Discarding peer after %@ while processing %@", exception.name, type);
            [self disconnectForFailure];
        }
    });
    CFRunLoopWakeUp([self.runLoop getCFRunLoop]);
}

- (void)processMessage:(NSData *)message type:(NSString *)type {
    @autoreleasepool {
        if (![self canExchangeMessages]) {
            if (_restoreCompletion) [self disconnectPeer];
            return;
        }
        if ([type isEqual:MSG_FEEFILTER]) {
            [self acceptFeeFilterMessage:message];
            return;
        }
        if ([type isEqual:MSG_HEADERS] && _normalHeaderRequests) {
            _normalHeaderRequests--;
            if (self.checkingMainnetHeaders) {
                if (_waitingForNormalHeaders && !_normalHeaderRequests) [self beginHeaderProbe];
                return;
            }
        } else if ([type isEqual:MSG_HEADERS] && self.checkingMainnetHeaders) {
            if (_historyTipHash && !_waitingForNormalHeaders)
                [self acceptHistoricalHeaders:message throughHeight:_historyStopHeight hash:_historyStopHash];
            else if (_locatorHeights || _buildingHeaders) [self acceptMainnetHeaders:message];
            return;
        } else if ([type isEqual:MSG_HEADERS]) {
            // We don't request unsolicited header announcements. Only a requested
            // wallet batch may enter the peer manager's database queue.
            return;
        }
        if ((self.status == BTPeerStatusConnecting || self.feeProbe) &&
            ![type isEqual:MSG_VERSION] && ![type isEqual:MSG_VERACK] && ![type isEqual:MSG_PING]) return;
        if (self.checkingMainnetHeaders) self.currentBlock = nil;
        if (self.currentBlock && ![MSG_TX isEqual:type]) { // if we receive a non-tx message, the merkleblock is done
            self.currentBlock = nil;
            self.currentTxHashes = nil;
            [self error:@"incomplete merkleblock %@, expected %u more tx", [NSString hexWithHash:self.currentBlock.blockHash]
                    , (int) self.currentTxHashes.count];
            return;
        }

        if ([MSG_VERSION isEqual:type]) [self acceptVersionMessage:message];
        else if ([MSG_VERACK isEqual:type]) [self acceptVerAckMessage:message];
        else if ([MSG_ADDR isEqual:type]) [self acceptAddrMessage:message];
        else if ([MSG_INV isEqual:type]) [self acceptInvMessage:message];
        else if ([MSG_TX isEqual:type]) [self acceptTxMessage:message];
        else if ([MSG_HEADERS isEqual:type]) [self acceptHeadersMessage:message];
        else if ([MSG_GETADDR isEqual:type]) [self acceptGetAddrMessage:message];
        else if ([MSG_GETDATA isEqual:type]) [self acceptGetDataMessage:message];
        else if ([MSG_NOTFOUND isEqual:type]) [self acceptNotFoundMessage:message];
        else if ([MSG_PING isEqual:type]) [self acceptPingMessage:message];
        else if ([MSG_PONG isEqual:type]) [self acceptPongMessage:message];
        else if ([MSG_MERKLEBLOCK isEqual:type]) [self acceptMerkleBlockMessage:message];
        else if ([MSG_REJECT isEqual:type]) [self acceptRejectMessage:message];
        else
            DDLogWarn(@"%@:%d dropping %@, length %u, not implemented", self.host, self.peerPort, type, (int) message.length);
    }
}

- (void)acceptVersionMessage:(NSData *)message {
    if (self.sentVerAck || self.status != BTPeerStatusConnecting) {
        [self disconnectForFailure];
        return;
    }
    NSUInteger l = 0;

    if (message.length < 85) {
        [self error:@"malformed version message, length is %u, should be > 84", (int) message.length];
        return;
    }

    _version = [message UInt32AtOffset:0];

    if (self.version < MIN_PROTO_VERSION) {
        [self error:@"protocol version %u not supported", self.version];
        return;
    }

    _peerServices = [message UInt64AtOffset:4];
    // Public BIP111 peers must advertise Bloom support. Custom nodes may grant
    // it individually, and restoring the chain tip only requires headers.
    if ((!_restoreCompletion && self.lacksBloomSupport) ||
        (self.feeProbe && self.version < FEEFILTER_VERSION)) {
        [self disconnectForFailure];
        return;
    }
    if ((_peerServices & NODE_BLAKE2B) != 0) {
        DDLogWarn(@"%@:%d follows the BLAKE2b chain", self.host, self.peerPort);
        [self disconnectForFailure];
        return;
    }
    _peerTimestamp = [message UInt64AtOffset:12] - NSTimeIntervalSince1970;
    _userAgent = [message stringAtOffset:80 length:&l];

    if (message.length < 80 + l + sizeof(uint32_t)) {
        [self error:@"malformed version message, length is %u, should be %lu", (int) message.length, 80 + l + 4];
        return;
    }

    _advertisedHeight = [message UInt32AtOffset:80 + l];
#if BITCOIN_TESTNET
    self.versionLastBlock = _advertisedHeight;
#endif
    
    if (message.length < 80 + l + sizeof(uint32_t) + 1){
        _relayTxesBeforeFilter = YES;
    } else {
        _relayTxesBeforeFilter = ((Byte *) message.bytes)[80 + l + sizeof(uint32_t)] != 0;
        if (!_restoreCompletion && !self.canRelayTx) {
            [self error:@"%@:%d can NOT relay tx, got version %d, useragent:\"%@\", %@", self.host, self.peerPort, self.version, self.userAgent];
            return;
        }
    }

    DDLogDebug(@"%@:%d got version %d, useragent:\"%@\", %@", self.host, self.peerPort, self.version, self.userAgent, self.canRelayTx ? @"can relay tx" : @"can NOT relay tx");
    
    if ((_peerServices & NODE_BITCOIN_CASH) == NODE_BITCOIN_CASH) {
        DDLogWarn(@"%@: Peer follows an incompatible block chain.", self);
        [self disconnectForFailure];
        return;
    }
    
    [self sendVerAckMessage];
}

- (BOOL)isWitnessSupported {
    return (_peerServices & NODE_WITNESS) == NODE_WITNESS;
}

- (void)acceptVerAckMessage:(NSData *)message {
    if (self.gotVerAck) {
        DDLogWarn(@"%@:%d got unexpected verack", self.host, self.peerPort);
        return;
    }

    self.pingTime = [NSDate timeIntervalSinceReferenceDate] - self.startTime; // use verack time as initial ping time
    self.startTime = 0;

    DDLogDebug(@"%@:%u got verack in %fs", self.host, self.peerPort, self.pingTime);
    self.gotVerAck = YES;
    [self didConnect];
}

//NOTE: since we connect only intermitently, a hostile node could flush the address list with bad values that would take
// several minutes to clear, after which we would fall back on DNS seeding.
// TODO: keep around at least 1000 nodes we've personally connected to.
// TODO: relay addresses
- (void)acceptAddrMessage:(NSData *)message {
    if (message.length > 0 && [message UInt8AtOffset:0] == 0) {
        DDLogDebug(@"%@:%d got addr with 0 addresses", self.host, self.peerPort);
        return;
    }
    else if (message.length < 5) {
        [self error:@"malformed addr message, length %u is too short", (int) message.length];
        return;
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSUInteger l, count = [message varIntAtOffset:0 length:&l];
    NSMutableArray *peers = [NSMutableArray array];

    if (count > 1000) {
        DDLogDebug(@"%@:%d dropping addr message, %u is too many addresses (max 1000)", self.host, self.peerPort, (int) count);
        return;
    }
    else if (message.length < l + count * 30) {
        [self error:@"malformed addr message, length is %u, should be %u for %u addresses", (int) message.length,
                    (int) (l + count * 30), (int) count];
        return;
    }
    else
        DDLogDebug(@"%@:%d got addr with %u addresses", self.host, self.peerPort, (int) count);

    for (NSUInteger off = l; off < l + 30 * count; off += 30) {
        NSTimeInterval timestamp = [message UInt32AtOffset:off] - NSTimeIntervalSince1970;
        uint64_t services = [message UInt64AtOffset:off + sizeof(uint32_t)];
        uint32_t address = CFSwapInt32BigToHost(*(const uint32_t *) ((const uint8_t *) message.bytes + off +
                sizeof(uint32_t) + 20));
        uint16_t port = CFSwapInt16BigToHost(*(const uint16_t *) ((const uint8_t *) message.bytes + off +
                sizeof(uint32_t) * 2 + 20));

        // if address time is more than 10 min in the future or older than reference date, set to 5 days old
        if (timestamp > now + 10 * 60 || timestamp < 0) timestamp = now - 5 * 24 * 60 * 60;

        // subtract two hours and add it to the list
        [peers addObject:[[BTPeer alloc] initWithAddress:address port:port timestamp:timestamp - 2 * 60 * 60
                                                services:services]];
    }

    if (self.status == BTPeerStatusConnected) [self.delegate peer:self relayedPeers:peers];
}

- (void)acceptInvMessage:(NSData *)message {
    NSUInteger l;
    uint64_t count = [message varIntAtOffset:0 length:&l];
    NSMutableOrderedSet *txHashes = [NSMutableOrderedSet orderedSet], *blockHashes = [NSMutableOrderedSet orderedSet];

    if (l == 0 || message.length < l + count * 36) {
        [self error:@"malformed inv message, length is %u, should be %u for %u items", (int) message.length,
                    (int) ((l == 0) ? 1 : l) + (int) count * 36, (int) count];
        return;
    }
    else if (count > MAX_GETDATA_HASHES) {
        DDLogDebug(@"%@:%u dropping inv message, %u is too many items, max is %d", self.host, self.peerPort, (int) count,
                MAX_GETDATA_HASHES);
        return;
    }
    if (!_bloomFilterSent) {
        DDLogDebug(@"%@:%d received inv. But we didn't send bloomfilter. Ignore", self.host, self.peerPort);
        return;
    }

    for (NSUInteger off = l; off < l + 36 * count; off += 36) {
        inv_t type = (inv_t) [message UInt32AtOffset:off];
        NSData *hash = [message hashAtOffset:off + sizeof(uint32_t)];

        if (!hash) continue;

        switch (type) {
            case tx:
                [txHashes addObject:hash];
                break;
            case block:
            case merkleblock:
            case witness_block:
            case witness_merkleblock:
                [blockHashes addObject:hash];
                break;
            default:
                break;
        }
    }

    DDLogDebug(@"%@:%u got inv with %u items %u tx %u block", self.host, self.peerPort, (int) count, (int) txHashes.count, (int) blockHashes.count);

    [blockHashes removeObjectsInArray:self.invBlockHashes];

    if (txHashes.count > 10000) { // this was happening on testnet, some sort of DOS/spam attack?
        DDLogDebug(@"%@:%u too many transactions, disconnecting", self.host, self.peerPort);
        [self error:@"too many transactions"];
//        [self disconnectPeer]; // disconnecting seems to be the easiest way to mitigate it
        return;
    }
    // to improve chain download performance, if we received 500 block hashes, we request the next 500 block hashes
    // immediately before sending the getdata request
//    if (blockHashes.count >= 500) {
//        [self sendGetBlocksMessageWithLocators:@[blockHashes.lastObject, blockHashes.firstObject] andHashStop:nil];
//    }

#if !BITCOIN_TESTNET
    if (blockHashes.count && self.synchronising && !self.checkingMainnetHeaders) {
        @synchronized (self) {
            if (!_bulkInventory) _bulkInventory = [NSMutableSet set];
            [_bulkInventory addObjectsFromArray:blockHashes.array];
            if (_bulkInventory.count > MAX_GETDATA_HASHES) {
                [self disconnectForFailure];
                return;
            }
        }
        uint32_t localHeight = self.localChainTip.blockNo;
        if (localHeight >= self.versionLastBlock) [self recheckAnnouncedBlockAfterHeight:localHeight];
    } else if (blockHashes.count && !_historyTipHash) {
        BTBlock *local = self.localChainTip;
        NSData *verifiedTip = self.verifiedTipHash;
        for (NSData *hash in blockHashes) {
            if ([hash isEqual:verifiedTip] || ([hash isEqual:local.blockHash] &&
                    [self matchesVerifiedHash:hash atHeight:local.blockNo])) continue;
            if (!_inventoryDuringProbe) _inventoryDuringProbe = [NSMutableSet set];
            [_inventoryDuringProbe addObject:hash];
        }
        if (_inventoryDuringProbe.count > MAX_GETDATA_HASHES) {
            [self disconnectForFailure];
            return;
        }
        if (!self.checkingMainnetHeaders) {
            [self removeVerifiedAnnouncements];
            if (_inventoryDuringProbe.count) [self recheckAnnouncedBlockAfterHeight:local.blockNo];
            else if ([local.blockHash isEqual:verifiedTip]) {
                if (!txHashes.count) return;
                [blockHashes removeAllObjects];
            }
        }
    }
#endif
    @synchronized (self.knownTxHashes) {
        [txHashes minusOrderedSet:self.knownTxHashes];
        [self.knownTxHashes unionOrderedSet:txHashes];
    }
    if (self.checkingMainnetHeaders) {
        if (txHashes.count) [self sendGetDataMessageWithTxHashes:txHashes.array andBlockHashes:@[]];
        return;
    }
    [self.invBlockHashes addObjectsFromArray:blockHashes.array];
    [self sendGetBlocksDataNextPieceWith:txHashes.array];

    if (([BTPeerManager instance].downloadPeer == nil || [self isEqual:[BTPeerManager instance].downloadPeer]) && blockHashes.count == 1) {
        [self sendPingMessage];
    }

    if (blockHashes.count > 0) {
        [self increaseBlockNo:blockHashes.count];
    }
}

- (void)sendGetBlocksDataNextPiece;{
    [self sendGetBlocksDataNextPieceWith:[NSArray new]];
}

- (void)sendGetBlocksDataNextPieceWith:(NSArray *)txHashes;{
    NSArray *blockHashesPiece = [self.invBlockHashes subarrayWithRange:NSMakeRange(0, MIN(GET_BLOCK_DATA_PIECE_SIZE, [self.invBlockHashes count]))];
    [self.invBlockHashes removeObjectsInArray:blockHashesPiece];

    if ([BTPeerManager instance].downloadPeer == nil || [self isEqual:[BTPeerManager instance].downloadPeer]) {
        [self sendGetDataMessageWithTxHashes:txHashes andBlockHashes:blockHashesPiece];
    } else if ([txHashes count] > 0) {
        [self sendGetDataMessageWithTxHashes:txHashes andBlockHashes:[NSArray new]];
    }
    if (blockHashesPiece.count > 0) {
        [self.currentBlockHashes addObjectsFromArray:blockHashesPiece];
        if (self.currentBlockHashes.count > MAX_GETDATA_HASHES) {
            [self.currentBlockHashes
                    removeObjectsInRange:NSMakeRange(0, self.currentBlockHashes.count - MAX_GETDATA_HASHES / 2)];
        }
        if (self.synchronising)
            [self.syncBlockHashes addObjectsFromArray:blockHashesPiece];
    }
}

- (void)increaseBlockNo:(int)blockCount; {
    if (self.synchronising) {
        _synchronisingBlockCount += blockCount;
    }
#if BITCOIN_TESTNET
    else {
        @synchronized (self) {
            self.incrementalBlockHeight += blockCount;
        }
    }
#endif
}

- (void)acceptTxMessage:(NSData *)message {
    BTTx *tx = [BTTx transactionWithMessage:message];

    if (!tx) {
        [self error:@"malformed tx message: %@", message];
        return;
    }

    [self processReceivedTransaction:tx message:message];
    [self finishRelayRequest:tx.txHash];
}

- (void)processReceivedTransaction:(BTTx *)tx message:(NSData *)message {
    DDLogDebug(@"%@:%u got tx %@", self.host, self.peerPort, [NSString hexWithHash:tx.txHash]);

    if ([self.currentTxHashes containsObject:tx.txHash]) {
        [self.currentTxHashes removeObject:tx.txHash];
        if (!self.currentBlock) return;
        [self.currentBlock.matchedTransactions addObject:tx];

        if (self.currentTxHashes.count == 0) { // we received the entire block including all matched tx
            BTBlock *block = self.currentBlock;

            self.currentBlock = nil;
            self.currentTxHashes = nil;
            self.pendingBlockData = self.requestedBlockHashes.count > 0;

            if (self.status == BTPeerStatusConnected) {
                if (self.synchronising && [self.syncBlockHashes containsObject:block.blockHash]) {
                    [self.syncBlockHashes removeObject:block.blockHash];
                    [self.syncBlocks addObject:block];
                    // Deliver the prefix now so an accepted match can update the wallet filter.
                    [self.delegate peer:self relayedBlocks:self.syncBlocks];
                    [self.syncBlocks removeAllObjects];
                } else {
                    [self.delegate peer:self relayedBlock:block];
                }

            }
        }
    } else {
        // A second copy of a matched transaction must wait for the same block decision.
        if (self.currentBlock && [self.currentBlock.txHashes containsObject:tx.txHash]) return;
        BOOL related = NO, checked = NO;
        @try {
            related = [[BTAddressManager instance] isTxRelated:tx];
            checked = YES;
        } @catch (NSException *exception) {
            DDLogWarn(@"Local transaction relevance check failed: %@", exception.name);
            // The lookup may have partially populated HD account IDs. Validate a fresh transaction.
            tx = [BTTx transactionWithMessage:message];
            if (!tx) return;
        }
        if (checked && related) {
            _unrelatedTxRelayCount = 0;
        } else if (checked) {
            _unrelatedTxRelayCount += 1;
            if (_unrelatedTxRelayCount > MAX_UNRELATED_TX_RELAY_COUNT) {
                [self disconnectWithError:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_RELAY_TO_MUCH_UNRELAY_TX
                                                          userInfo:@{NSLocalizedDescriptionKey : @"connect timeout"}]];
                return;
            }
        }

        BOOL valid = YES;
        valid &= [tx verify];
        if (valid && ![tx hasDustOut]) {
            if (self.status == BTPeerStatusConnected) [self.delegate peer:self relayedTransaction:tx confirmed:NO];
//            [self checkDependencyWith:tx];
        }
        // do not check dependency now, may check it in future
        /*
        if (self.needToRequestDependencyDict[tx.txHash] == nil || ((NSArray *)self.needToRequestDependencyDict[tx.txHash]).count == 0) {
            if ([[BTAddressManager instance] isTxRelated:tx]) {
                _unrelatedTxRelayCount = 0;
            } else {
                _unrelatedTxRelayCount += 1;
                if (_unrelatedTxRelayCount > MAX_UNRELATED_TX_RELAY_COUNT) {
                    [self disconnectWithError:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_RELAY_TO_MUCH_UNRELAY_TX
                                                                              userInfo:@{NSLocalizedDescriptionKey : @"connect timeout"}]];
                    return;
                }
            }
        }

        // check dependency
        NSDictionary *dependency = [[BTTxProvider instance] getTxDependencies:tx];
        NSMutableArray *needToRequest = [NSMutableArray new];
        BOOL valid = YES;
        for (NSUInteger i = 0; i < tx.inputIndexes.count; i++) {
            BTTx *prevTx = dependency[tx.inputHashes[i]];
            if (prevTx == nil) {
                [needToRequest addObject:tx.inputHashes[i]];
            } else {
                if (prevTx.outs.count <= [tx.inputIndexes[i] unsignedIntegerValue]){
                    valid = NO;
                    break;
                }
                NSData *outScript = ((BTOut *)prevTx.outs[[tx.inputIndexes[i] unsignedIntegerValue]]).outScript;
                BTScript *pubKeyScript = [[BTScript alloc] initWithProgram:outScript];
                BTScript *script = [[BTScript alloc] initWithProgram:tx.inputSignatures[i]];
                script.tx = tx;
                script.index = i;
                valid &= [script correctlySpends:pubKeyScript and:YES];

                if (!valid)
                    break;
            }
        }
        valid &= [tx verify];
        if (valid && needToRequest.count == 0) {
            if (self.status == BTPeerStatusConnected) [self.delegate peer:self relayedTransaction:tx];
            [self checkDependencyWith:tx];
        } else if (valid && needToRequest.count > 0) {
            for (NSData *txHash in needToRequest) {
                if (self.needToRequestDependencyDict[txHash] == nil) {
                    NSMutableArray *txs = [NSMutableArray new];
                    [txs addObject:tx];
                    self.needToRequestDependencyDict[txHash] = txs;
                } else {
                    NSMutableArray *txs = self.needToRequestDependencyDict[txHash];
                    [txs addObject:tx];
                }
            }
            [self sendGetDataMessageWithTxHashes:needToRequest andBlockHashes:@[]];
        }
        */
    }
}

- (void)checkDependencyWith:(BTTx *)tx; {
    NSArray *needCheckDependencyTxs = self.needToRequestDependencyDict[tx.txHash];
    if (needCheckDependencyTxs == nil) {
        return;
    } else {
        [self.needToRequestDependencyDict removeObjectForKey:tx.txHash];
    }
    NSMutableArray *invalidTxs = [NSMutableArray new];
    NSMutableArray *checkedTxs = [NSMutableArray new];
    for (BTTx *eachTx in needCheckDependencyTxs) {
        BOOL valid = YES;
        for (BTIn *btIn in eachTx.ins) {
            if ([btIn.prevTxHash isEqualToData:tx.txHash]) {
                if ([tx getOut:btIn.prevOutSn] != nil) {
                    BTOut *out = [tx getOut:btIn.prevOutSn];
                    NSData *outScript = out.outScript;
                    BTScript *pubKeyScript = [[BTScript alloc] initWithProgram:outScript];
                    BTScript *script = [[BTScript alloc] initWithProgram:btIn.inSignature];
                    script.tx = eachTx;
                    script.index = btIn.prevOutSn;
                    valid &= [script correctlySpends:pubKeyScript and:YES];
                } else {
                    valid = NO;
                }
                if (!valid)
                    break;
            }
        }
        if (valid) {
            BOOL stillNeedDependency = NO;
            for (NSArray *array in self.needToRequestDependencyDict.allValues) {
                if ([array containsObject:eachTx]) {
                    stillNeedDependency = YES;
                    break;
                }
            }
            if (!stillNeedDependency) {
                if (self.status == BTPeerStatusConnected) [self.delegate peer:self relayedTransaction:eachTx confirmed:NO];
                [checkedTxs addObject:eachTx];
            }
        } else {
            [invalidTxs addObject:eachTx];
        }
    }
    for (BTTx *eachTx in invalidTxs) {
        DDLogWarn(@"%@:%u tx:[%@] is invalid.", self.host, self.peerPort, [NSString hexWithHash:eachTx.txHash]);
        [self clearInvalidTxFromDependencyDict:eachTx];
    }
    for (BTTx *eachTx in checkedTxs) {
        [self checkDependencyWith:eachTx];
    }
}

- (void)checkDependencyWithNotFoundMsg:(NSData *)txHash; {
    // when receive not found msg, we consider this tx is confirmed.
    NSArray *needCheckDependencyTxs = self.needToRequestDependencyDict[txHash];
    if (needCheckDependencyTxs == nil) {
        return;
    } else {
        [self.needToRequestDependencyDict removeObjectForKey:txHash];
    }
    NSMutableArray *checkedTxs = [NSMutableArray new];
    for (BTTx *eachTx in needCheckDependencyTxs) {
        BOOL stillNeedDependency = NO;
        for (NSArray *array in self.needToRequestDependencyDict.allValues) {
            if ([array containsObject:eachTx]) {
                stillNeedDependency = YES;
                break;
            }
        }
        if (!stillNeedDependency) {
            if (self.status == BTPeerStatusConnected) [self.delegate peer:self relayedTransaction:eachTx confirmed:NO];
            [checkedTxs addObject:eachTx];
        }
    }
    for (BTTx *eachTx in checkedTxs) {
        [self checkDependencyWith:eachTx];
    }
}

- (void)clearInvalidTxFromDependencyDict:(BTTx *)tx; {
    for (NSMutableArray *array in self.needToRequestDependencyDict.allValues) {
        if ([array containsObject:tx]) {
            [array removeObject:tx];
        }
    }
    NSArray *subTxs = self.needToRequestDependencyDict[tx.txHash];
    if (subTxs != nil) {
        [self.needToRequestDependencyDict removeObjectForKey:tx.txHash];
        for (BTTx *eachTx in subTxs) {
            [self clearInvalidTxFromDependencyDict:eachTx];
        }
    }
}

- (void)acceptHeadersMessage:(NSData *)message {
    NSUInteger l, count = (NSUInteger) [message varIntAtOffset:0 length:&l];

    if (!message.length || count > 2000 || message.length != l + 81 * count) {
        [self error:@"malformed headers message, length is %u, should be %u for %u items", (int) message.length,
                    (int) ((l == 0) ? 1 : l) + (int) count * 81, (int) count];
        return;
    }

    DDLogDebug(@"%@:%u got %u headers", self.host, self.peerPort, (int) count);

    NSMutableArray *headers = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger off = l; off < message.length; off += 81) @autoreleasepool {
        BTBlock *block = [BTBlock blockWithMessage:[message subdataWithRange:NSMakeRange(off, 81)]];
        if (!block.valid) {
            [self error:@"invalid block header %@", [NSString hexWithHash:block.blockHash]];
            return;
        }
        [headers addObject:block];
    }
    if (self.status == BTPeerStatusConnected) [self.delegate peer:self relayedHeaders:headers];
}

- (void)acceptGetAddrMessage:(NSData *)message {
    DDLogDebug(@"%@:%u got getaddr", self.host, self.peerPort);

    [self sendAddrMessage];
}

- (void)acceptGetDataMessage:(NSData *)message {
    NSUInteger l, count = (NSUInteger) [message varIntAtOffset:0 length:&l];

    if (l == 0 || message.length < l + count * 36) {
        [self error:@"malformed getdata message, length is %u, should be %u for %u items", (int) message.length,
                    (int) ((l == 0) ? 1 : l) + (int) count * 36, (int) count];
        return;
    }
    else if (count > MAX_GETDATA_HASHES) {
        DDLogWarn(@"%@:%u dropping getdata message, %u is too many items, max is %d", self.host, self.peerPort, (int) count,
                MAX_GETDATA_HASHES);
        return;
    }

    DDLogDebug(@"%@:%u got getdata with %u items", self.host, self.peerPort, (int) count);

    NSMutableData *notFound = [NSMutableData data];

    for (NSUInteger off = l; off < l + count * 36; off += 36) {
        inv_t type = [message UInt32AtOffset:off];
        NSData *hash = [message hashAtOffset:off + sizeof(uint32_t)];
        BTTx *transaction = nil;

        if (!hash) continue;

        switch (type) {
            case tx:
            case witness_tx:
                transaction = [self.delegate peer:self requestedTransaction:hash];

                if (transaction) {
                    [self sendMessage:[transaction toData] type:MSG_TX];
                    break;
                }

                // fall through
            default:
                [notFound appendUInt32:type];
                [notFound appendData:hash];
                break;
        }
    }

    if (notFound.length > 0) {
        NSMutableData *msg = [NSMutableData data];

        [msg appendVarInt:notFound.length / 36];
        [msg appendData:notFound];
        [self sendMessage:msg type:MSG_NOTFOUND];
    }
}

- (void)acceptNotFoundMessage:(NSData *)message {
    NSUInteger l, count = [message varIntAtOffset:0 length:&l];

    if (l > message.length || count > (message.length - l) / 36) {
        [self error:@"malformed notfound message"];
        return;
    }
    for (NSUInteger off = l; off < l + count * 36; off += 36) {
        inv_t type = [message UInt32AtOffset:off];
        NSData *hash = [message hashAtOffset:off + sizeof(uint32_t)];
        if (type == tx || type == witness_tx) [self finishRelayRequest:hash];
        if (type == tx) {
            [self checkDependencyWithNotFoundMsg:hash];
        }
    }

    DDLogDebug(@"%@:%u got notfound with %u items", self.host, self.peerPort, (int) count);
}

- (void)acceptPingMessage:(NSData *)message {
    if (message.length < sizeof(uint64_t)) {
        [self error:@"malformed ping message, length is %u, should be 4", (int) message.length];
        return;
    }

    DDLogDebug(@"%@:%u got ping", self.host, self.peerPort);

    [self sendMessage:message type:MSG_PONG];
}

- (void)acceptPongMessage:(NSData *)message {
    if (message.length < sizeof(uint64_t)) {
        [self error:@"malformed pong message, length is %u, should be 4", (int) message.length];
        return;
    }
    else if ([message UInt64AtOffset:0] != self.localNonce) {
        [self error:@"pong message contained wrong nonce: %llu, expected: %llu", [message UInt64AtOffset:0],
                    self.localNonce];
        return;
    }
    else if (self.startTime < 1) {
        DDLogDebug(@"%@:%d got unexpected pong", self.host, self.peerPort);
        return;
    }

    NSTimeInterval pingTime = [NSDate timeIntervalSinceReferenceDate] - self.startTime;

    // 50% low pass filter on current ping time
    self.pingTime = self.pingTime * 0.5 + pingTime * 0.5;
    self.startTime = 0;

    DDLogDebug(@"%@:%u got pong in %fs", self.host, self.peerPort, self.pingTime);
}

- (void)acceptMerkleBlockMessage:(NSData *)message {
    // Bitcoin nodes don't support querying arbitrary transactions, only transactions not yet accepted in a block. After
    // a merkle block message, the remote node is expected to send tx messages for the tx referenced in the block. When a
    // non-tx message is received we should have all the tx in the merkle block.

    BTBlock *block = [BTBlock blockWithMessage:message];

    if (!block.totalTransactions || !block.valid) {
        [self error:@"invalid merkleblock"];
        return;
    }
    else {
        DDLogDebug(@"%@:%u got merkleblock %@ %lu txs", self.host, self.peerPort, [NSString hexWithHash:block.blockHash], (unsigned long) block.txHashes.count);
    }

    NSMutableOrderedSet *txHashes = [NSMutableOrderedSet orderedSetWithArray:block.txHashes ?: @[]];
    self.currentTxHashes = txHashes;
    if (self.checkingMainnetHeaders) return;
    [self.currentBlockHashes removeObject:block.blockHash];
    [self.requestedBlockHashes removeObject:block.blockHash];
    self.pendingBlockData = txHashes.count > 0 || self.requestedBlockHashes.count > 0;
    if ([self.requestedBlockHashes countForObject:block.blockHash] > 0) {
        // block was refetched, drop this one
        DDLogDebug(@"%@:%d dropping refetched block %@", self.host, self.peerPort, [NSString hexWithHash:block.blockHash]);
        return;
    }

    // wait util we get all the tx messages before processing the block
    if (txHashes.count > 0) {
        block.matchedTransactions = [NSMutableArray array];
        self.currentBlock = block;
    }
    else {
        if (self.status == BTPeerStatusConnected) {
            if (self.synchronising && [self.syncBlockHashes containsObject:block.blockHash]) {
                [self.syncBlockHashes removeObject:block.blockHash];
                [self.syncBlocks addObject:block];
                if (self.syncBlockHashes.count == 0 && self.syncBlocks.count > 0) {
                    [self.delegate peer:self relayedBlocks:self.syncBlocks];
                    [self.syncBlocks removeAllObjects];
                } else if (self.syncBlocks.count >= RELAY_BLOCK_COUNT_WHEN_SYNC) {
                    [self.delegate peer:self relayedBlocks:self.syncBlocks];
                    [self.syncBlocks removeAllObjects];
                }
            } else {
                [self.delegate peer:self relayedBlock:block];
            }
        }
    }
    if (self.currentBlockHashes.count == 0) {
        BOOL waitingLogged = NO;
        while ([[BTPeerManager instance] waitingTaskCount] > MAX_PEER_MANAGER_WAITING_TASK_COUNT) {
            if (!waitingLogged) {
                DDLogDebug(@"%@:%u waiting for PeerManager task count %d", self.host, self.peerPort, [[BTPeerManager instance] waitingTaskCount]);
                waitingLogged = YES;
            }
            [NSThread sleepForTimeInterval:PEER_MANAGER_MAX_TASK_CHECKING_INTERVAL];
        }
        if (self.invBlockHashes.count > 0) {
            [self sendGetBlocksDataNextPiece];
        } else {
            [self sendGetBlocksMessageWithLocators:@[block.blockHash, [BTBlockChain instance].blockLocatorArray.firstObject] andHashStop:nil];
        }
    }
}

// described in BIP61: https://gist.github.com/gavinandresen/7079034
- (void)acceptRejectMessage:(NSData *)message {
    NSUInteger off = 0, l = 0;
    NSString *type = [message stringAtOffset:0 length:&off];
    uint8_t code = [message UInt8AtOffset:off++];
    NSString *reason = [message stringAtOffset:off length:&l];
    NSData *txHash = ([MSG_TX isEqual:type]) ? [message hashAtOffset:off + l] : nil;

    DDLogWarn(@"%@:%u rejected %@ code: 0x%x reason: \"%@\"%@%@", self.host, self.peerPort, type, code, reason,
            txHash ? @" txid: " : @"", txHash ? [NSString hexWithHash:txHash] : @"");
}

#pragma mark - hash

#define FNV32_PRIME  0x01000193u
#define FNV32_OFFSET 0x811C9dc5u

// FNV32-1a hash of the ip address and port number: http://www.isthe.com/chongo/tech/comp/fnv/index.html#FNV-1a
- (NSUInteger)hash {
    uint32_t hash = FNV32_OFFSET;

    hash = (hash ^ ((self.peerAddress >> 24) & 0xff)) * FNV32_PRIME;
    hash = (hash ^ ((self.peerAddress >> 16) & 0xff)) * FNV32_PRIME;
    hash = (hash ^ ((self.peerAddress >> 8) & 0xff)) * FNV32_PRIME;
    hash = (hash ^ (self.peerAddress & 0xff)) * FNV32_PRIME;
    hash = (hash ^ ((self.peerPort >> 8) & 0xff)) * FNV32_PRIME;
    hash = (hash ^ (self.peerPort & 0xff)) * FNV32_PRIME;

    return hash;
}

// two peer objects are equal if they share an ip address and port number
- (BOOL)isEqual:(id)object {
    return self == object || ([object isKindOfClass:[BTPeer class]] && self.peerAddress == [(BTPeer *) object peerAddress]);
}

#pragma mark - NSStreamDelegate

- (void)stream:(NSStream *)aStream handleEvent:(NSStreamEvent)eventCode {
    switch (eventCode) {
        case NSStreamEventOpenCompleted:
            DDLogDebug(@"%@:%d %@ stream connected in %fs", self.host, self.peerPort,
                    aStream == self.inputStream ? @"input" : aStream == self.outputStream ? @"output" : @"unkown",
                    [NSDate timeIntervalSinceReferenceDate] - self.startTime);

            if (aStream == self.outputStream) {
                self.startTime = [NSDate timeIntervalSinceReferenceDate]; // don't count connect time in ping time
                [self refreshCheckTimeOut];
            }

            // fall through to send any queued output
        case NSStreamEventHasSpaceAvailable:
            if (aStream != self.outputStream) return;

            [self flushOutput];

            break;

        case NSStreamEventHasBytesAvailable: {
            if (aStream != self.inputStream || _readDeferred) return;

            NSUInteger messages = 0, bytes = 0;
            while (self.status != BTPeerStatusDisconnected && self.inputStream.hasBytesAvailable) @autoreleasepool {
                // Each deferred callback retains its full payload. Let the socket run loop
                // process this batch in order before reading another, even on a busy stream.
                if (messages >= PEER_READ_BATCH_MESSAGES || bytes >= PEER_READ_BATCH_BYTES) {
                    _readDeferred = YES;
                    CFRunLoopPerformBlock(self.runLoop.getCFRunLoop, kCFRunLoopCommonModes, ^{
                        if (self.inputStream != aStream) return;
                        self->_readDeferred = NO;
                        if (self.status != BTPeerStatusDisconnected) {
                            [self stream:aStream handleEvent:NSStreamEventHasBytesAvailable];
                        }
                    });
                    CFRunLoopWakeUp(self.runLoop.getCFRunLoop);
                    return;
                }
                NSData *message = nil;
                NSString *type = nil;
                NSInteger headerLen = self.msgHeader.length, payloadLen = self.msgPayload.length, l = 0;
                uint32_t length = 0, checksum = 0;

                if (headerLen < HEADER_LENGTH) { // read message header
                    self.msgHeader.length = HEADER_LENGTH;
                    l = [self.inputStream read:(uint8_t *) self.msgHeader.mutableBytes + headerLen
                                     maxLength:self.msgHeader.length - headerLen];

                    if (l < 0) {
                        DDLogDebug(@"%@:%u error reading message", self.host, self.peerPort);
                        goto reset;
                    }

                    self.msgHeader.length = headerLen + l;
                    if (l == 0) return;

                    // consume one byte at a time, up to the magic number that starts a new message header
                    while (self.msgHeader.length >= sizeof(uint32_t) &&
                            [self.msgHeader UInt32AtOffset:0] != BITCOIN_MAGIC_NUMBER) {
#if DEBUG
                        printf("%c", *(const char *) self.msgHeader.bytes);
#endif
                        [self.msgHeader replaceBytesInRange:NSMakeRange(0, 1) withBytes:NULL length:0];
                    }

                    if (self.msgHeader.length < HEADER_LENGTH) continue; // wait for more stream input
                }

                if ([self.msgHeader UInt8AtOffset:15] != 0) { // verify msg type field is null terminated
                    [self error:@"malformed message header: %@", self.msgHeader];
                    goto reset;
                }

                type = [NSString stringWithUTF8String:(const char *) self.msgHeader.bytes + 4];
                length = [self.msgHeader UInt32AtOffset:16];
                checksum = [self.msgHeader UInt32AtOffset:20];

                if (length > MAX_MSG_LENGTH) { // check message length
                    [self error:@"error reading %@, message length %u is too long", type, length];
                    goto reset;
                }

                if (payloadLen < length) { // read message payload
                    self.msgPayload.length = length;
                    l = [self.inputStream read:(uint8_t *) self.msgPayload.mutableBytes + payloadLen
                                     maxLength:self.msgPayload.length - payloadLen];

                    if (l < 0) {
                        DDLogError(@"%@:%u error reading %@", self.host, self.peerPort, type);
                        goto reset;
                    }

                    self.msgPayload.length = payloadLen + l;
                    if (l == 0) return;
                    if (self.msgPayload.length < length) continue; // wait for more stream input
                }

                if (*(const uint32_t *) self.msgPayload.SHA256_2.bytes != checksum) { // verify checksum
                    [self error:@"error reading %@, invalid checksum %x, expected %x, payload length:%u, expected "
                                        "length:%u, SHA256_2:%@", type, *(const uint32_t *) self.msgPayload.SHA256_2.bytes, checksum,
                                (int) self.msgPayload.length, length, self.msgPayload.SHA256_2];
                    goto reset;
                }

                message = self.msgPayload;
                self.msgPayload = [NSMutableData data];
                messages++;
                bytes += message.length;
                [self acceptMessage:message type:type]; // process message

                reset:          // reset for next message
                self.msgHeader.length = self.msgPayload.length = 0;
            }

            break;
        }
        case NSStreamEventErrorOccurred:
            DDLogWarn(@"%@:%u error connecting, %@", self.host, self.peerPort, aStream.streamError);
            [self disconnectWithError:aStream.streamError streamEnded:YES];
            break;

        case NSStreamEventEndEncountered:
            DDLogWarn(@"%@:%u connection closed", self.host, self.peerPort);
            [self disconnectWithError:nil streamEnded:YES];
            break;

        default:
            DDLogWarn(@"%@:%u unknown network stream eventCode:%u", self.host, self.peerPort, (int) eventCode);
    }
}

#pragma mark - help method

- (void)checkTimeOut {
    [self performSelector:@selector(disconnectWithError:)
               withObject:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_TIMEOUT_CODE
                                          userInfo:@{NSLocalizedDescriptionKey : @"connect timeout"}]
               afterDelay:CONNECT_TIMEOUT];
}

- (void)refreshCheckTimeOut {
    [NSObject cancelPreviousPerformRequestsWithTarget:self]; // cancel pending socket connect timeout
    [self checkTimeOut];
}

- (void)connectFail; {
    [self connectError];
}

- (void)connectSucceed; {
    self.peerConnectedCnt = 1;
    self.timestamp = [[NSDate new] timeIntervalSinceReferenceDate];
    [[BTPeerProvider instance] connectSucceed:self.peerAddress];
}

- (void)connectError; {
    if (self.connectionInterrupted && !self.connectionFailed) return;
    // Match the same endpoint as stop, including the port of a custom connection.
    [BTPeerProvider.instance removePeers:@[self]];
}

- (uint32_t)displayLastBlock {
    @synchronized (self) {
        if (self.status != BTPeerStatusConnected) return 0;
        uint32_t height = self.versionLastBlock + self.incrementalBlockHeight;
        return MAX(height, self.announcedHeight);
    }
}

- (BOOL)relayTxesBeforeFilter{
    return _relayTxesBeforeFilter;
}

- (BOOL)canRelayTx{
    return self.relayTxesBeforeFilter;
}
@end
