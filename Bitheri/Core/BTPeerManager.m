//
//  BTPeerManager.m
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

#import "BTPeerManager.h"
#import "BTBloomFilter.h"
#import "BTTx.h"
#import "BTIn.h"
#import "BTOut.h"
#import "BTAddressManager.h"
#import <netdb.h>
#import "BTPeerProvider.h"
#import "BTTxProvider.h"
#import <openssl/asn1t.h>
#import "BTHDAccount.h"

#if BITCOIN_TESTNET
static const char *dns_seeds[] = { "testnet-seed.bitcoin.petertodd.org", "testnet-seed.bluematt.me" };
#else // main net
static const char *dns_seeds[] = {
        "seed.bitcoin.sipa.be", "seed.bitcoinstats.com", "dnsseed.bitcoin.dashjr.org", "seed.bitcoin.jonasschnelli.ch", "dnsseed.emzy.de", "seed.btc.petertodd.org"
};
#endif

#define MAX_FAILED_COUNT (6)

NSString *const BITHERI_DONE_SYNC_FROM_SPV = @"bitheri_done_sync_from_spv";

static NSNumber *peerEndpoint(BTPeer *peer) {
    return @(((uint64_t)peer.peerAddress << 16) | peer.peerPort);
}

@interface BTPeerManager ()

@property(nonatomic, strong) NSMutableSet *abandonPeers;
@property(nonatomic, strong) NSMutableSet *mutableConnectedPeers;
@property(nonatomic, assign) uint32_t tweak, syncStartHeight, filterUpdateHeight;
@property(nonatomic, strong) BTBloomFilter *bloomFilter;
@property(nonatomic, assign) double filterFpRate;
@property(nonatomic, assign) NSUInteger taskId, connectFailure;
//@property (nonatomic, assign) NSTimeInterval earliestKeyTime;
@property(nonatomic, assign) NSTimeInterval lastSyncProgress;
@property(nonatomic, assign) NSUInteger syncTimeoutGeneration;
// Identity guards asynchronous results. Only the peer queue accesses the excluded endpoints.
@property(atomic, strong) NSMutableSet<NSNumber *> *reconnectAttempt;
@property(atomic, strong) NSObject *reconnectRetry;
@property(nonatomic, strong) NSObject *refillRetry;
@property(nonatomic) NSTimeInterval refillDelay;
@property(nonatomic, strong) NSMutableSet<NSNumber *> *peerCooldown;
@property(nonatomic) NSUInteger interruptedPeerCount;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *peerFailureTimes;
@property(nonatomic) NSTimeInterval reconnectDelay;
@property(atomic) UIApplicationState appState;
@property(nonatomic, strong) NSObject *feeSearch;
@property(nonatomic, strong) BTPeer *feeProbe;
@property(nonatomic, strong) NSEnumerator<BTPeer *> *feeCandidates;
@property(nonatomic, strong) NSMutableDictionary *txRelays;
@property(nonatomic, strong) NSMutableDictionary<NSData *, BTTx *> *publishedTx;
@property(nonatomic, strong) NSMutableDictionary<NSData *, NSHashTable<BTPeer *> *> *publishTimeouts;
@property(nonatomic, strong) NSOperationQueue *q;
@property(atomic, weak) BTBlock *restoringTip;
@property(nonatomic) uint32_t suggestedHeight, reportingPeer;
@property(nonatomic) NSTimeInterval lastHeightCheck;
@property(atomic, strong, readwrite) BTBlock *pendingHeightCheck;
@property(atomic) BOOL disconnectingPeers;
// Stop cleanup and connection notifications access this flag on different queues.
@property(atomic) BOOL connectionEstablished;
@property(atomic, strong) BTPeer *refreshingStandby;

@end

@implementation BTPeerManager

@synthesize connectionEstablished = _connected;

+ (instancetype)instance {
    static id singleton = nil;
    static dispatch_once_t onceToken = 0;

    dispatch_once(&onceToken, ^{
        srand48(time(NULL)); // seed psudo random number generator (for non-cryptographic use only!)
        singleton = [self new];
    });

    return singleton;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;

//    _earliestKeyTime = [[BTAddressManager sharedInstance] creationTime];
    _mutableConnectedPeers = [NSMutableSet set];
    _abandonPeers = [NSMutableSet set];
    _tweak = (uint32_t) mrand48();
    _taskId = UIBackgroundTaskInvalid;
    _appState = UIApplicationStateInactive;
    _q = [[NSOperationQueue alloc] init];
    _q.name = @"net.bither.peermanager";
    _q.maxConcurrentOperationCount = 1;
    if ([_q respondsToSelector:@selector(setQualityOfService:)]) {
        if (@available(iOS 8.0, *)) {
            _q.qualityOfService = NSQualityOfServiceUserInitiated;
        } else {
            // Fallback on earlier versions
        }
    }
    _txRelays = [NSMutableDictionary dictionary];
    _publishedTx = [NSMutableDictionary dictionary];
    _publishTimeouts = [NSMutableDictionary dictionary];
    _blockChain = [BTBlockChain instance];
    _running = NO;

    NSMutableArray *txs = [NSMutableArray arrayWithArray:[[BTTxProvider instance] getPublishedTxs]];

    for (BTTx *tx in txs) {
        if (tx.blockNo != TX_UNCONFIRMED) continue;
        self.publishedTx[tx.txHash] = tx; // add unconfirmed tx to mem pool
    }

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(feeSearchActivityChanged:)
            name:UIApplicationDidBecomeActiveNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(feeSearchActivityChanged:)
            name:UIApplicationDidEnterBackgroundNotification object:nil];

    return self;
}

- (BOOL)connected {
    // A caught-up wallet has no download peer. A handshake alone is not a connection.
    if (!self.connectionEstablished || !self.running || self.disconnectingPeers) return NO;
    for (BTPeer *peer in self.connectedPeers) {
        if (peer.status == BTPeerStatusConnected) return YES;
    }
    return NO;
}

- (NSSet *)connectedPeers {
    @synchronized (self.mutableConnectedPeers) {
        return [self.mutableConnectedPeers copy];
    }
}

- (NSUInteger)connectedPeerCount {
    @synchronized (self.mutableConnectedPeers) {
        return self.mutableConnectedPeers.count;
    }
}

- (BOOL)addConnectedPeer:(BTPeer *)peer maxPeerCount:(NSUInteger)maxPeerCount {
    @synchronized (self.mutableConnectedPeers) {
        if (self.mutableConnectedPeers.count >= maxPeerCount ||
                [self.mutableConnectedPeers containsObject:peer]) {
            return NO;
        }
        [self.mutableConnectedPeers addObject:peer];
        return YES;
    }
}

- (void)removeConnectedPeer:(BTPeer *)peer {
    @synchronized (self.mutableConnectedPeers) {
        [self.mutableConnectedPeers removeObject:peer];
    }
}

- (NSSet<BTPeer *> *)detachConnectedPeers {
    @synchronized (self.mutableConnectedPeers) {
        NSSet *previous = [self.mutableConnectedPeers copy];
        [self.mutableConnectedPeers removeAllObjects];
        return previous;
    }
}

- (void)removeDisconnectedPeers {
    @synchronized (self.mutableConnectedPeers) {
        NSSet *disconnectedPeers = [self.mutableConnectedPeers objectsPassingTest:^BOOL(BTPeer *peer, BOOL *stop) {
            // Let the close callback apply the retry policy before this slot is reused.
            return peer.status == BTPeerStatusDisconnected && !peer.connectionFailed && !peer.connectionInterrupted;
        }];
        [self.mutableConnectedPeers minusSet:disconnectedPeers];
    }
}

- (void)setCustomPeerDnsOrIp:(NSString *)dnsOrIp port:(uint16_t)port {
    @synchronized (self) {
        self.customPeerDnsOrIp = dnsOrIp;
        self.customPeerPort = port;
        self.restoringTip = nil;
        [self.q addOperationWithBlock:^{
            if (dnsOrIp.length) [self cancelFeeProbe];
            else [self tryNextFeePeer];
        }];
    }
}

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (uint32_t)lastBlockHeight {
    return self.blockChain.lastBlock.blockNo;
}

- (double)syncProgress {
    if (self.synchronizing && self.syncStartHeight > 0 && self.downloadPeer != nil
            && self.lastBlockHeight >= self.syncStartHeight
            && self.lastBlockHeight <= self.downloadPeer.versionLastBlock) {
        return (double) (self.lastBlockHeight - self.syncStartHeight) / (double) (self.downloadPeer.versionLastBlock - self.syncStartHeight);
    } else {
        return -1.0;
    }
}

- (void)sendSyncProgressNotification; {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerSyncProgressNotification object:@(self.syncProgress)];
    });
}

- (BOOL)doneSyncFromSPV {
    NSUserDefaults *userDefaults = [NSUserDefaults standardUserDefaults];
    return [userDefaults boolForKey:BITHERI_DONE_SYNC_FROM_SPV];
}

- (void)requestBloomFilterRecalculate {
    _bloomFilter = nil;
}

- (void)refreshBloomFilterAndMempool {
    [self.q addOperationWithBlock:^{
        if (!self.running || self.disconnectingPeers) return;
        [self requestBloomFilterRecalculate];
        for (BTPeer *peer in self.connectedPeers) {
            if (peer.status == BTPeerStatusConnected) {
                [peer refreshBloomFilterAndMempool:[self peerBloomFilter:peer]];
            }
        }
    }];
}

- (BTBloomFilter *)bloomFilter {
    if (_bloomFilter) return _bloomFilter;

    self.filterUpdateHeight = self.lastBlockHeight;
    self.filterFpRate = BLOOM_DEFAULT_FALSEPOSITIVE_RATE;

    if (self.lastBlockHeight + 500 < self.downloadPeer.versionLastBlock) {
        self.filterFpRate = BLOOM_REDUCED_FALSEPOSITIVE_RATE; // lower false positive rate during chain sync
    }
    else if (self.lastBlockHeight < self.downloadPeer.versionLastBlock) { // partially lower fp rate if we're nearly synced
        self.filterFpRate -= (BLOOM_DEFAULT_FALSEPOSITIVE_RATE - BLOOM_REDUCED_FALSEPOSITIVE_RATE) *
                (self.downloadPeer.versionLastBlock - self.lastBlockHeight) / BLOCK_DIFFICULTY_INTERVAL;
    }

    NSArray *outs = [[BTAddressManager instance] outs];

    NSUInteger elemCount = [[BTAddressManager instance] allAddresses].count * 2 + outs.count + ([BTAddressManager instance].hasHDAccountHot ? [BTAddressManager instance].hdAccountHot.elementCountForBloomFilter : 0) + ([BTAddressManager instance].hasHDAccountMonitored ? [BTAddressManager instance].hdAccountMonitored.elementCountForBloomFilter : 0);
    elemCount += 100;
    BTBloomFilter *filter = [[BTBloomFilter alloc] initWithFalsePositiveRate:self.filterFpRate
                                                             forElementCount:elemCount
                                                                       tweak:self.tweak flags:BLOOM_UPDATE_ALL];


    for (BTAddress *addr in [[BTAddressManager instance] allAddresses]) { // add addresses to watch for any tx receiveing money to the wallet
        NSData *hash = addr.address.addressToHash160;
        if (hash && ![filter containsData:hash]) [filter insertData:hash];

        if (addr.pubKey)
            [filter insertData:addr.pubKey];
    }

    for (NSData *utxo in outs) {
        if (![filter containsData:utxo]) [filter insertData:utxo];
    }

    if ([BTAddressManager instance].hasHDAccountHot) {
        [[BTAddressManager instance].hdAccountHot addElementsForBloomFilter:filter];
    }

    if ([BTAddressManager instance].hasHDAccountMonitored) {
        [[BTAddressManager instance].hdAccountMonitored addElementsForBloomFilter:filter];
    }

    _bloomFilter = filter;
    return _bloomFilter;
}

- (int)waitingTaskCount; {
    return self.q.operationCount;
}

#pragma mark - peer & sync

// Keep failures out of both pending DNS replies and discovery immediately after a restart.
- (void)excludeFailedPeer:(BTPeer *)peer {
    NSNumber *endpoint = peerEndpoint(peer);
    [self.reconnectAttempt addObject:endpoint];
    if (!self.peerFailureTimes) self.peerFailureTimes = [NSMutableDictionary dictionary];
    self.peerFailureTimes[endpoint] = @(NSDate.timeIntervalSinceReferenceDate);
}

- (BOOL)failedRecently:(NSNumber *)endpoint {
    NSNumber *failure = self.peerFailureTimes[endpoint];
    if (!failure) return NO;
    NSTimeInterval elapsed = NSDate.timeIntervalSinceReferenceDate - failure.doubleValue;
    return elapsed >= 0 && elapsed < CONNECT_TIMEOUT;
}

// Snapshot once per discovery so expiry between the two seed replies cannot reintroduce a failure.
- (NSMutableSet<NSNumber *> *)recentFailures {
    NSMutableSet *excluded = [NSMutableSet set];
    for (NSNumber *endpoint in self.peerFailureTimes.allKeys) {
        if ([self failedRecently:endpoint]) [excluded addObject:endpoint];
        else [self.peerFailureTimes removeObjectForKey:endpoint];
    }
    return excluded;
}

// Give other peers a chance without deleting a previously verified address.
- (void)deferPeer:(BTPeer *)peer {
    NSNumber *endpoint = peerEndpoint(peer);
    if ([self.peerCooldown containsObject:endpoint]) return;
    if (!self.peerCooldown) self.peerCooldown = [NSMutableSet set];
    NSMutableSet *cooldown = self.peerCooldown;
    [cooldown addObject:endpoint];
    BOOL interrupted = peer.connectionInterrupted && !peer.connectionFailed;
    if (interrupted) self.interruptedPeerCount++;
    __weak BTPeerManager *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(CONNECT_TIMEOUT * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BTPeerManager *manager = weakSelf;
        [manager.q addOperationWithBlock:^{
            if (manager.peerCooldown != cooldown) return;
            [cooldown removeObject:endpoint];
            if (interrupted) {
                manager.interruptedPeerCount--;
                [manager retryInterruptedPeers];
            } else if (!cooldown.count) [manager refillForegroundPeers];
        }];
    });
}

- (NSArray *)availablePeers:(NSArray *)peers {
    if (!self.peerCooldown.count && !self.reconnectAttempt.count) return peers;
    NSMutableArray *available = [NSMutableArray array];
    for (BTPeer *peer in peers) {
        NSNumber *endpoint = peerEndpoint(peer);
        if ([self.peerCooldown containsObject:endpoint]) continue;
        // Explicitly configured peers keep their existing retry policy.
        if (!peer.customPeer && [self.reconnectAttempt containsObject:endpoint]) continue;
        [available addObject:peer];
    }
    return available;
}

- (NSArray *)localPeersWithMaxPeerCount:(int)maxPeerCount {
    NSMutableOrderedSet *bestPeers = [NSMutableOrderedSet orderedSetWithArray:[self availablePeers:[self getPeersFromCustomPeer]]];
    if (bestPeers.count < maxPeerCount) {
        NSArray *cached = [BTPeerProvider.instance getPeersWithLimit:maxPeerCount + (int)self.peerCooldown.count];
        [bestPeers addObjectsFromArray:[self availablePeers:cached]];
    }
    return bestPeers.array;
}

- (void)resolvePeersWithBloom:(BOOL)bloom completion:(void (^)(NSArray *))completion {
    NSObject *attempt = self.reconnectAttempt;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if ([self peerSessionStopped] || self.reconnectAttempt != attempt) return;
        NSArray *peers = [self peersFromDNSWithBloom:bloom];
        [self.q addOperationWithBlock:^{ completion(peers); }];
    });
}

// Match Android's parallel DNS lookup and limit each group of seeds to five seconds.
- (NSArray<BTPeer *> *)peersFromDNSWithBloom:(BOOL)bloom {
    uint64_t services = bloom ? NODE_NETWORK | NODE_BLOOM : NODE_NETWORK;
    NSMutableArray *results = [NSMutableArray array];
    dispatch_group_t group = dispatch_group_create();
    for (NSUInteger i = 0; i < sizeof(dns_seeds) / sizeof(*dns_seeds); i++) {
        NSString *host = [NSString stringWithUTF8String:dns_seeds[i]];
        if (bloom) host = [@"x5." stringByAppendingString:host]; // NODE_NETWORK | NODE_BLOOM
        dispatch_group_async(group, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM };
            struct addrinfo *addresses = NULL;
            if (getaddrinfo(host.UTF8String, NULL, &hints, &addresses)) return;
            NSMutableArray *peers = [NSMutableArray array];
            for (struct addrinfo *p = addresses; p; p = p->ai_next) {
                uint32_t ip = ntohl(((struct sockaddr_in *)p->ai_addr)->sin_addr.s_addr);
                [peers addObject:[[BTPeer alloc] initWithAddress:ip port:BITCOIN_STANDARD_PORT
                        timestamp:NSDate.timeIntervalSinceReferenceDate - 3 * 86400 - arc4random_uniform(4 * 86400)
                        services:services]];
            }
            freeaddrinfo(addresses);
            @synchronized (results) { [results addObjectsFromArray:peers]; }
        });
    }
    dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    // Late DNS responses may still arrive. Shuffle a snapshot, never the shared array.
    NSMutableArray *snapshot;
    @synchronized (results) { snapshot = results.mutableCopy; }
    for (NSUInteger i = snapshot.count; i > 1; i--) {
        [snapshot exchangeObjectAtIndex:i - 1 withObjectAtIndex:arc4random_uniform((uint32_t)i)];
    }
    return snapshot;
}

- (void)addRelayedPeers:(NSArray *)peers; {
    NSMutableArray *result = [NSMutableArray new];
    for (BTPeer *peer in peers) {
        if (![self.abandonPeers containsObject:@(peer.peerAddress)]) {
            [result addObject:peer];
        }
    }
    [[BTPeerProvider instance] addPeers:result];
    [[BTPeerProvider instance] cleanPeers];
}

- (NSArray *)getPeersFromCustomPeer {
    NSString *host;
    uint16_t port;
    @synchronized (self) {
        host = self.customPeerDnsOrIp;
        port = self.customPeerPort;
    }
    return [BTPeerManager getPeersFromCustomPeer:host port:port];
}

+ (NSArray *)getPeersFromCustomPeer:(NSString *)dnsOrIp port:(uint16_t)port {
    NSMutableArray *result = [NSMutableArray new];
    if (dnsOrIp == NULL) {
        return result;
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    struct hostent *h = gethostbyname([dnsOrIp UTF8String]);
    for (int j = 0; h != NULL && h->h_addr_list[j] != NULL; j++) {
        uint32_t addr = CFSwapInt32BigToHost(((struct in_addr *) h->h_addr_list[j])->s_addr);

        // give dns peers a timestamp between 3 and 7 days ago
        BTPeer *peer = [[BTPeer alloc] initWithAddress:addr port:port
                timestamp:now - 24 * 60 * 60 * (3 + drand48() * 4) services:NODE_NETWORK];
        peer.customPeer = YES;
        [result addObject:peer];
    }
    return result;
}

- (void)verifyRestoredTip:(BTBlock *)tip completion:(void (^)(BOOL))completion {
    [self verifyRestoredTip:tip checkpoint:BTBlockChain.instance.spvCheckpoint completion:completion];
}

- (void)verifyRestoredTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint completion:(void (^)(BOOL))completion {
    if (!tip.isMain || tip.blockPrev.length != 32 || tip.blockRoot.length != 32 ||
        ![BTBlockChain isValidSPVBlock:checkpoint]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    BTBlock *snapshot = [BTBlock blockWithMessage:tip.toDataWithHash];
    snapshot.blockNo = tip.blockNo;
    if (![snapshot.blockHash isEqual:tip.blockHash]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    self.restoringTip = snapshot;
    void (^finish)(BOOL) = ^(BOOL verified) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(verified && self.restoringTip == snapshot);
        });
    };
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (self.restoringTip != snapshot) {
            finish(NO);
            return;
        }
        [BTPeer restoreMainnetHeaders];
        NSMutableOrderedSet *peers = [NSMutableOrderedSet orderedSetWithArray:[self getPeersFromCustomPeer]];
        [peers addObjectsFromArray:[[BTPeerProvider instance] getPeersWithLimit:3]];
        [self verifyRestoredTip:snapshot checkpoint:checkpoint candidates:peers.array.objectEnumerator tryDNS:YES completion:finish];
    });
}

- (void)verifyRestoredTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint
               candidates:(NSEnumerator *)candidates tryDNS:(BOOL)tryDNS
               completion:(void (^)(BOOL))completion {
    // A reset replaces the snapshot even when the wallet is still at the same height.
    if (tip != self.restoringTip) {
        completion(NO);
        return;
    }
    BTPeer *peer = candidates.nextObject;
    if (peer) {
        [peer verifyRestoredTip:tip checkpoint:checkpoint shouldContinue:^BOOL{
            return self.restoringTip == tip;
        } completion:^(BOOL verified) {
            if (verified) completion(YES);
            else [self verifyRestoredTip:tip checkpoint:checkpoint candidates:candidates tryDNS:tryDNS completion:completion];
        }];
    } else if (tryDNS) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (tip != self.restoringTip) {
                completion(NO);
                return;
            }
            NSArray *peers = [self peersFromDNSWithBloom:NO];
            NSArray *fallback = [peers subarrayWithRange:NSMakeRange(0, MIN(peers.count, 3))];
            [self verifyRestoredTip:tip checkpoint:checkpoint candidates:fallback.objectEnumerator tryDNS:NO completion:completion];
        });
    } else {
        completion(NO);
    }
}

- (void)start {
    @synchronized (self) {
        if (self.running) {
            // The app may resume while discovery is backing off. Keep live peers and handshakes.
            if (!self.connected) [self.q addOperationWithBlock:^{
                if (!self.running || self.connected || self.disconnectingPeers) return;
                self.reconnectRetry = nil;
                self.connectFailure = 0;
                [self reconnect];
            }];
            return;
        }
        DDLogDebug(@"peer manager start");
        self.running = YES;
        // rebuild bloom filter
        _bloomFilter = nil;
        [self.q addOperationWithBlock:^{
            if (!self.running) return;
            self.connectFailure = 0;
            [self reconnect];
        }];
    }

}

- (void)initAddress {
    [self.q addOperationWithBlock:^{
        [[BTAddressManager instance] initAddress];
    }];
}

- (void)cancelFeeProbe {
    BTPeer *probe = self.feeProbe;
    self.feeProbe = nil;
    [probe disconnectPeer];
}

- (BOOL)inForeground {
    return self.appState == UIApplicationStateActive;
}

- (BOOL)needsForegroundPeers {
    // Reuse normal discovery only for a live session. Network policy and explicit stops stay with PeerUtil.
    return self.inForeground && self.connected && BTSettings.instance.getAppMode != COLD &&
            self.connectedPeerCount < BTSettings.instance.maxPeerConnections;
}

- (void)refillForegroundPeers {
    if (!self.refillRetry && [self needsForegroundPeers]) [self reconnect];
}

// A failed refill must never delay recovery if the last live peer disconnects.
- (void)scheduleForegroundRefill {
    if (self.reconnectAttempt || self.refillRetry || self.peerCooldown.count || ![self needsForegroundPeers]) return;
    self.refillDelay = self.refillDelay ? MIN(60, self.refillDelay * 2) : CONNECT_TIMEOUT;
    NSObject *retry = self.refillRetry = [NSObject new];
    __weak BTPeerManager *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.refillDelay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BTPeerManager *manager = weakSelf;
        [manager.q addOperationWithBlock:^{
            if (manager.refillRetry != retry) return;
            manager.refillRetry = nil;
            [manager refillForegroundPeers];
        }];
    });
}

- (void)feeSearchActivityChanged:(NSNotification *)notification {
    BOOL active = [notification.name isEqual:UIApplicationDidBecomeActiveNotification];
    self.appState = active ? UIApplicationStateActive : UIApplicationStateBackground;
    [self.q addOperationWithBlock:^{
        if (active) {
            [self refillForegroundPeers];
            [self tryNextFeePeer];
        } else {
            self.refillRetry = nil;
            self.refillDelay = 0;
            [self cancelFeeProbe];
        }
    }];
}

- (void)peerRelayStateChanged:(BTPeer *)peer {
    [self.q addOperationWithBlock:^{
        if ([self.connectedPeers member:peer] == peer) [self tryNextFeePeer];
    }];
}

- (BTPeer *)feeStandby {
    if (BITCOIN_TESTNET || !self.inForeground || !self.connected || self.synchronizing ||
        self.refreshingStandby || self.pendingHeightCheck || !self.doneSyncFromSPV ||
        BTSettings.instance.getAppMode == COLD) return nil;
    @synchronized (self) {
        if (self.customPeerDnsOrIp.length) return nil;
    }
    NSSet *peers = self.connectedPeers;
    if (peers.count != BTSettings.instance.maxPeerConnections) return nil;
    BTPeer *best = [self bestPeerIn:peers startingWith:nil];
    if (!best || ![self.blocksRemainingForSend isEqual:@0]) return nil;
    BTPeer *standby = nil;
    for (BTPeer *peer in peers) {
        if (peer.status != BTPeerStatusConnected || !peer.isHighFeeRelay) return nil;
        if (peer != best && peer != self.downloadPeer && peer.isIdleForReplacement) standby = peer;
    }
    // Only watch relay requests when no standby is currently free.
    if (!standby && !self.feeProbe) {
        for (BTPeer *peer in peers) {
            if (peer != best && peer != self.downloadPeer &&
                [peer isIdleForReplacementWithRelayNotification:YES]) return peer;
        }
    }
    return standby;
}

- (BOOL)deferredForFeeProbe:(BTPeer *)peer {
    NSNumber *endpoint = peerEndpoint(peer);
    return [self.peerCooldown containsObject:endpoint] || [self failedRecently:endpoint];
}

- (NSArray *)feeProbeBatchFrom:(NSArray *)seeds {
    NSUInteger limit = BTSettings.instance.maxPeerConnections;
    NSMutableSet *seen = [NSMutableSet setWithSet:[self.connectedPeers valueForKey:@"peerAddress"]];
    NSMutableArray *batch = [NSMutableArray array];
    for (NSUInteger source = 0; source < 2 && batch.count < limit; source++) {
        NSArray *choices = source == 0 ? seeds : [BTPeerProvider.instance getPeersWithLimit:MAX_PEERS_COUNT];
        for (BTPeer *peer in choices) {
            if ([self deferredForFeeProbe:peer]) continue;
            NSNumber *ip = @(peer.peerAddress);
            if ([seen containsObject:ip] || [self.abandonPeers containsObject:ip]) continue;
            [seen addObject:ip];
            [batch addObject:peer];
            if (batch.count == limit) break;
        }
    }
    return batch;
}

// One bounded batch per manager start. Keep the remaining candidates across
// foreground changes and successful replacements. Only stop resets the search.
- (void)tryNextFeePeer {
    if (self.feeProbe || (self.feeSearch && !self.feeCandidates) || ![self feeStandby]) return;
    if (!self.feeSearch) {
        NSObject *attempt = self.feeSearch = [NSObject new];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSArray *seeds = [self peersFromDNSWithBloom:YES];
            [self.q addOperationWithBlock:^{
                if (self.feeSearch != attempt || !self.running || self.disconnectingPeers) return;
                self.feeCandidates = [self feeProbeBatchFrom:seeds].objectEnumerator;
                [self tryNextFeePeer];
            }];
        });
        return;
    }
    NSSet *connected = [self.connectedPeers valueForKey:@"peerAddress"];
    BTPeer *peer;
    while ((peer = self.feeCandidates.nextObject)) {
        if ([self deferredForFeeProbe:peer]) continue;
        if ([connected containsObject:@(peer.peerAddress)] || [self.abandonPeers containsObject:@(peer.peerAddress)]) continue;
        self.feeProbe = peer;
        peer.feeProbe = YES;
        peer.delegate = self;
        [peer connectPeer];
        return;
    }
    self.feeCandidates = nil;
}

- (BOOL)admitFeeProbe:(BTPeer *)peer {
    if (self.feeProbe != peer || !peer.isLowFeeRelay || peer.conflictsWithStrongerChain ||
        peer.versionLastBlock != self.lastBlockHeight || ![peer.verifiedTipHash isEqual:self.blockChain.lastBlock.blockHash] ||
        [[self.connectedPeers valueForKey:@"peerAddress"] containsObject:@(peer.peerAddress)]) return NO;
    BTPeer *standby = [self feeStandby];
    if (!standby) return NO;
    // A getdata request may have started since standby selection.
    @synchronized (standby) {
        if (!self.inForeground || !self.running || self.disconnectingPeers ||
            peer.status != BTPeerStatusConnected || !peer.isLowFeeRelay || !standby.isIdleForReplacement) return NO;
        @synchronized (self.mutableConnectedPeers) {
            [self.mutableConnectedPeers addObject:peer];
            [self.mutableConnectedPeers removeObject:standby];
        }
        // Intentional rotation is not a network failure.
        standby.delegate = nil;
        [standby disconnectPeer];
    }
    self.feeProbe = nil;
    peer.feeProbe = NO;
    for (NSMutableSet *relays in self.txRelays.allValues) [relays removeObject:standby];
    [BTPeerProvider.instance addPeers:@[peer]];
    return YES;
}

- (void)scheduleReconnectWithError:(NSError *)error {
    // A verified peer already has a retry deadline. Don't stack backoff or fail a background fetch.
    if ([self peerSessionStopped] || self.connected || self.reconnectRetry || self.interruptedPeerCount) return;
    self.reconnectDelay = self.reconnectDelay ? MIN(60, self.reconnectDelay * 2) : 5;
    NSObject *retry = self.reconnectRetry = [NSObject new];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self peerSessionStopped] || self.reconnectRetry != retry) return;
        [NSNotificationCenter.defaultCenter postNotificationName:BTPeerManagerSyncFailedNotification
                object:nil userInfo:error ? @{@"error" : error} : nil];
    });
    __weak BTPeerManager *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.reconnectDelay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BTPeerManager *manager = weakSelf;
        [manager.q addOperationWithBlock:^{
            if (manager.reconnectRetry != retry) return;
            manager.reconnectRetry = nil;
            if (!manager.running || manager.connected) return;
            manager.connectFailure = 0;
            [manager reconnect];
        }];
    });
}

- (int)peerLimit:(int)maxPeerCount {
    return self.appState == UIApplicationStateBackground
            ? MIN(maxPeerCount, BTSettings.instance.maxBackgroundPeerConnections) : maxPeerCount;
}

- (BOOL)canContinueReconnect:(NSObject *)attempt {
    if (self.reconnectAttempt != attempt) return NO;
    if (![self peerSessionStopped] && !self.reconnectRetry) return YES;
    self.reconnectAttempt = nil;
    return NO;
}

- (void)connectPeers:(NSArray *)peers maxPeerCount:(int)maxPeerCount {
    for (BTPeer *peer in peers) {
        int limit = [self peerLimit:maxPeerCount];
        if ([self peerSessionStopped] || self.connectedPeerCount >= limit) break;
        if ([self addConnectedPeer:peer maxPeerCount:limit]) {
            peer.delegate = self;
            [peer connectPeer];
        }
    }
}

- (void)retryInterruptedPeers {
    int limit = [self peerLimit:BTSettings.instance.maxPeerConnections];
    if ([self peerSessionStopped] || self.connectedPeerCount >= limit) return;
    if (self.reconnectAttempt) {
        // A slow seed lookup can still supply other peers. Don't wait for it or launch a second one.
        [self connectPeers:[self localPeersWithMaxPeerCount:limit] maxPeerCount:limit];
    } else {
        [self reconnect];
    }
}

// Start cached handshakes first. Apply seed results only to the discovery that requested them.
- (void)fillPeerSlots:(int)maxPeerCount withBloom:(BOOL)bloom completion:(void (^)(void))completion {
    if (self.connectedPeerCount >= [self peerLimit:maxPeerCount]) {
        completion();
        return;
    }
    NSObject *attempt = self.reconnectAttempt;
    [self resolvePeersWithBloom:bloom completion:^(NSArray *results) {
        if (![self canContinueReconnect:attempt]) return;
        NSArray *peers = [self availablePeers:results];
        if (peers.count) {
            [BTPeerProvider.instance addPeers:peers];
            [self connectPeers:peers maxPeerCount:maxPeerCount];
        }
        if (bloom) [self fillPeerSlots:maxPeerCount withBloom:NO completion:completion];
        else completion();
    }];
}

- (void)reconnect {
    if (!self.running)
        return;
    
    [self.q addOperationWithBlock:^{
        if (!self.running || self.disconnectingPeers || self.reconnectAttempt || self.reconnectRetry) return;
        self.refillRetry = nil;
        NSObject *attempt = self.reconnectAttempt = [self recentFailures];
        [BTPeer restoreMainnetHeaders];
        [self maxPeerCountWithCompletion:^(int maxPeerCount) {
            // maxPeerCountWithCompletion: switches queues to read UIApplication state.
            // Return to the peer manager's serial queue before accessing connectedPeers;
            // concurrent reconnect completions can otherwise mutate NSMutableSet at once.
            [self.q addOperationWithBlock:^{
                if (![self canContinueReconnect:attempt]) return;
                [self removeDisconnectedPeers];
                NSUInteger before = self.connectedPeerCount;
                if (before >= maxPeerCount) {
                    self.reconnectAttempt = nil;
                    return;
                }
                [self connectPeers:[self localPeersWithMaxPeerCount:maxPeerCount] maxPeerCount:maxPeerCount];
                [self fillPeerSlots:maxPeerCount withBloom:!BITCOIN_TESTNET completion:^{
                    self.reconnectAttempt = nil;
                    NSUInteger connectedPeerCount = [self connectedPeerCount];
                    [self sendPeerCountChangeNotification:(int)connectedPeerCount];
                    // Partial progress resets the backoff, but still leaves slots to fill.
                    if (!connectedPeerCount || connectedPeerCount > before) self.refillDelay = 0;
                    if (connectedPeerCount) [self scheduleForegroundRefill];
                    if (connectedPeerCount == 0) {
                        [self.downloadPeer setSynchronising:NO];
                        [self syncStopped:NO];
                        [self scheduleReconnectWithError:[NSError errorWithDomain:@"bitheri" code:1
                                userInfo:@{NSLocalizedDescriptionKey : @"no peers found"}]];
                    }
                }];
            }];
        }];
    }];
}

- (void)stop {
    @synchronized (self) {
        // A restored wallet can be proving its tip before the regular peer session starts.
        self.restoringTip = nil;
        if (!self.running) return;
        DDLogDebug(@"peer manager stop");
        // An immediate restart must not reuse the previous session's peers for sending.
        self.disconnectingPeers = YES;
        self.running = NO;
        self.pendingHeightCheck = nil;
        // clear bloom filter
        _bloomFilter = nil;
        self.connectionEstablished = NO;
        self.syncStartHeight = 0;
        [self sendConnectedChangeNotification];
        [self sendSyncProgressNotification];
        [self.q addOperationWithBlock:^{
            // Detach even pending handshakes before a queued restart can select the same addresses.
            NSSet<BTPeer *> *previous = [self detachConnectedPeers];
            BTPeer *downloadPeer = self.downloadPeer;
            self.connectionEstablished = NO;
            self.downloadPeer = nil;
            self.refreshingStandby = nil;
            [self endSyncSession:NO];
            self.reconnectAttempt = nil;
            self.reconnectRetry = nil;
            self.reconnectDelay = 0;
            self.refillRetry = nil;
            self.refillDelay = 0;
            self.peerCooldown = nil;
            self.interruptedPeerCount = 0;
            [self cancelFeeProbe];
            self.feeSearch = nil;
            self.feeCandidates = nil;
            [self.publishTimeouts removeAllObjects];
            [self.txRelays removeAllObjects];
            self.suggestedHeight = 0;
            self.lastHeightCheck = 0;
            NSMutableArray<BTPeer *> *failed = [NSMutableArray array];
            for (BTPeer *peer in previous) {
                if (peer.connectionFailed) {
                    [self excludeFailedPeer:peer];
                    [failed addObject:peer];
                }
                if (peer.status != BTPeerStatusDisconnected) [peer disconnectPeer];
                // disconnectPeer marks the socket disconnected before we remove its send guard.
                peer.delegate = nil;
            }
            // The old callbacks are ignored. Retire confirmed failures before the next queued discovery.
            if (failed.count) [BTPeerProvider.instance removePeers:failed];
            [downloadPeer setSynchronising:NO];
            if (previous.count) [self sendPeerCountChangeNotification:0];
            self.disconnectingPeers = NO;
        }];
    }
}

- (void)afterPendingPeerTasks:(dispatch_block_t)completion {
    // Never block the caller or run wallet reload inside the queue it checks for idleness.
    NSBlockOperation *reload = [NSBlockOperation blockOperationWithBlock:completion];
    for (NSOperation *pending in self.q.operations) [reload addDependency:pending];
    [[NSOperationQueue new] addOperation:reload];
}

- (void)clearPeers {
    [self stop];
    [[BTPeerProvider instance] recreate];
}

- (void)clearPeerAndRestart {
    [self clearPeers];
    [self start];
}

// The serial peer queue has no persistent run loop. Check the session again on that queue.
- (void)scheduleSyncTimeoutAfter:(NSTimeInterval)delay {
    NSUInteger generation = ++self.syncTimeoutGeneration;
    __weak BTPeerManager *weakSelf = self;
    __weak BTPeer *peer = self.downloadPeer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BTPeerManager *manager = weakSelf;
        [manager.q addOperationWithBlock:^{
            if (generation != manager.syncTimeoutGeneration || !manager.running || !manager.synchronizing ||
                    manager.downloadPeer != peer || manager.downloadPeer.status != BTPeerStatusConnected) return;
            [manager syncTimeout];
        }];
    });
}

- (void)syncTimeout {
    if (self.downloadPeer.checkingMainnetHeaders) {
        // The peer bounds its own proof. A pending check is not wallet progress.
        [self scheduleSyncTimeoutAfter:PROTOCOL_TIMEOUT];
        return;
    }
    // A newly verified interval or stronger tip can finish just before the wallet deadline.
    NSTimeInterval verified = self.downloadPeer.lastVerifiedAdvance;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now < self.lastSyncProgress) self.lastSyncProgress = now;
    NSTimeInterval progress = verified > now ? self.lastSyncProgress : MAX(verified, self.lastSyncProgress);
    NSTimeInterval remaining = PROTOCOL_TIMEOUT - (now - progress);
    if (remaining > 0) {
        [self scheduleSyncTimeoutAfter:remaining];
    } else {
        DDLogDebug(@"%@:%d chain sync timed out", self.downloadPeer.host, self.downloadPeer.peerPort);
        [self.downloadPeer disconnectForFailure];
    }
}

- (void)endSyncSession:(BOOL)isSendSyncProgress {
    self.syncTimeoutGeneration++;
    self.synchronizing = NO;
    self.syncStartHeight = 0;
    if (isSendSyncProgress) {
        [self sendSyncProgressNotification];
    }
    if (self.taskId != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:self.taskId];
        self.taskId = UIBackgroundTaskInvalid;
    }
}

- (void)syncStopped:(BOOL)isSendSyncProgress {
    [self endSyncSession:isSendSyncProgress];
    self.bloomFilter = nil;
    if ([self peerSessionStopped]) return;
    for (BTPeer *peer in self.connectedPeers) {
        [peer sendFilterLoadMessage:[self peerBloomFilter:peer]];
        for (BTTx *tx in [self publishedTransactions]) {
            if (tx.source > 0 && tx.source <= MAX_PEERS_COUNT) {
                [peer sendInvMessageWithTxHash:tx.txHash];
            }
        }
        [peer sendMemPoolMessage];
    }
    [self tryNextFeePeer];
}

- (void)peerNetworkError:(BTPeer *)peer {
    [peer connectFail];
    [self removeConnectedPeer:peer];
}

- (void)peerAbandon:(BTPeer *)peer; {
    [self excludeFailedPeer:peer];
    [peer connectError];
    [self removeConnectedPeer:peer];
    [self.abandonPeers addObject:@(peer.peerAddress)];
    [peer disconnectWithError:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_DISCONNECT_CODE
                                              userInfo:@{NSLocalizedDescriptionKey : @"peer is abandon"}]];
    [self reconnect];
}

#pragma mark - publish tx;

// Publication and getdata can originate outside the serial peer queue.
- (NSArray<BTTx *> *)publishedTransactions {
    @synchronized (self.publishedTx) {
        return self.publishedTx.allValues;
    }
}

- (BTTx *)publishedTransactionForHash:(NSData *)txHash {
    @synchronized (self.publishedTx) {
        return self.publishedTx[txHash];
    }
}

- (void)publishTransaction:(BTTx *)transaction completion:(void (^)(NSError *error))completion {
    BOOL signedTransaction = [transaction isSigned];
    if (!signedTransaction || transaction.txHash.length != 32) {
        if (completion) {
            completion([NSError errorWithDomain:@"bitheri" code:401
                                       userInfo:@{NSLocalizedDescriptionKey : signedTransaction ?
                                               @"bitcoin transaction missing a valid hash" : @"bitcoin transaction not signed"}]);
        }
        return;
    }

    BOOL writeFailed = NO;
    [[BTAddressManager instance] registerTx:transaction withTxNotificationType:txSend confirmed:NO writeFailed:&writeFailed];
    if (writeFailed) {
        if (completion) {
            completion([NSError errorWithDomain:@"bitheri" code:ERR_TX_WRITE_FAILED
                                       userInfo:@{NSLocalizedDescriptionKey : @"Could not save the outgoing transaction."}]);
        }
        return;
    }
    @synchronized (self.publishedTx) {
        self.publishedTx[transaction.txHash] = transaction;
    }

    if (completion) {
        completion(nil);
    }

    [self.q addOperationWithBlock:^{
        [self announceTransaction:transaction];
    }];
}

// The participant table also identifies this particular announcement of the transaction.
// Only the peer queue owns it, and an old timeout must not keep sockets alive.
- (void)announceTransaction:(BTTx *)transaction {
    NSData *hash = [transaction.txHash copy];
    if (!self.running || self.disconnectingPeers || [self publishedTransactionForHash:hash] != transaction) return;
    [self.publishTimeouts removeObjectForKey:hash];
    NSHashTable<BTPeer *> *participants = [NSHashTable hashTableWithOptions:
            NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    for (BTPeer *peer in self.connectedPeers) {
        if (peer.status != BTPeerStatusConnected) continue;
        [participants addObject:peer];
        [peer sendInvMessageWithTxHash:hash];
    }
    if (!participants.count) return;
    self.publishTimeouts[hash] = participants;
    __weak BTPeerManager *weakSelf = self;
    __weak NSHashTable *weakParticipants = participants;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(PROTOCOL_TIMEOUT * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BTPeerManager *manager = weakSelf;
        NSHashTable *attempt = weakParticipants;
        if (!attempt) return;
        [manager.q addOperationWithBlock:^{
            [manager expireAnnouncement:hash participants:attempt];
        }];
    });
}

- (void)expireAnnouncement:(NSData *)hash participants:(NSHashTable<BTPeer *> *)participants {
    if (self.publishTimeouts[hash] != participants) return;
    [self.publishTimeouts removeObjectForKey:hash];
    if (!self.running || self.disconnectingPeers || ![self publishedTransactionForHash:hash]) return;
    NSSet *current = self.connectedPeers;
    for (BTPeer *peer in participants) {
        // BTPeer equality compares addresses. A new connection can have the same address.
        if ([current member:peer] == peer && peer.status == BTPeerStatusConnected) [peer disconnectPeer];
    }
}

// transaction is considered verified when all peers have relayed it
- (BOOL)transactionIsVerified:(NSData *)txHash {
    //BUG: XXXX received transactions remain unverified until disconnecting/reconnecting
    return [self.txRelays[txHash] count] >= [self connectedPeerCount];
}

- (void)setBlockHeight:(uint)height forTxHashes:(NSArray *)txHashes {
    if (height != TX_UNCONFIRMED) {
        // update all address 's tx and balance
        for (BTAddress *address in [[BTAddressManager instance] allAddresses]) {
            [address setBlockHeight:height forTxHashes:txHashes];
        }

        [self removeConfirmedTransactions:txHashes];
    }
}

- (void)removeConfirmedTransactions:(NSArray<NSData *> *)txHashes {
    if (!txHashes.count) return;
    [self.publishTimeouts removeObjectsForKeys:txHashes];
    @synchronized (self.publishedTx) {
        [self.publishedTx removeObjectsForKeys:txHashes];
    }
    [self.txRelays removeObjectsForKeys:txHashes];
}

- (void)removeConfirmedTransactionsInBlocks:(NSArray<BTBlock *> *)blocks {
    for (BTBlock *block in blocks) {
        if (block.totalTransactions) [self removeConfirmedTransactions:block.txHashes];
    }
}

#pragma mark - BTPeerDelegate

- (BOOL)peerSessionStopped {
    // stop marks the session immediately, even if a database write delays disconnects.
    return !self.running || self.disconnectingPeers;
}

- (BOOL)hasLocalTipForPeer:(BTPeer *)peer {
    if (!peer || peer.checkingMainnetHeaders) return NO;
    BTBlock *local = self.blockChain.lastBlock;
#if BITCOIN_TESTNET
    return local.blockNo >= peer.versionLastBlock;
#else
    if (peer.hasPendingBulkInventory || peer.conflictsWithStrongerChain || local.blockNo < peer.versionLastBlock)
        return NO;
    if (local.blockNo == peer.versionLastBlock) {
        if (![peer matchesVerifiedHash:local.blockHash atHeight:local.blockNo]) return NO;
    } else if (![peer agreesWithCachedTip:local]) return NO;
    // A disconnected peer's higher work is a fork guard, not a permanent send threshold.
    if (!peer.hasBestVerifiedWork) {
        for (BTPeer *other in self.connectedPeers) {
            if (other.status == BTPeerStatusConnected && !other.conflictsWithStrongerChain &&
                [other compareChainWork:peer] == NSOrderedDescending) return NO;
        }
    }
    return YES;
#endif
}

// Retained forks require proof from the checkpoint or strictly greater chain work.
- (BOOL)prepareLocalChainForPeer:(BTPeer *)peer {
#if !BITCOIN_TESTNET
    if (peer.checkingMainnetHeaders || peer.status != BTPeerStatusConnected || peer.conflictsWithStrongerChain) return NO;
    BTBlock *tip = self.blockChain.lastBlock;
    uint32_t checkpointHeight = BTBlockChain.instance.spvCheckpoint.blockNo;
    if (!checkpointHeight) return NO;
    NSData *historicalTip = [peer historicalHashAtHeight:tip.blockNo];
    if ((tip.blockNo < checkpointHeight && (!historicalTip || [tip.blockHash isEqual:historicalTip])) ||
        [peer matchesVerifiedHash:tip.blockHash atHeight:tip.blockNo] ||
        (tip.blockNo > peer.versionLastBlock && [peer agreesWithCachedTip:tip])) return YES;
    NSData *verifiedTip = peer.verifiedTipHash;
    NSMutableArray *suffix = [NSMutableArray array];
    BTBlock *ancestor = tip;
    while (ancestor && ![peer matchesVerifiedHash:ancestor.blockHash atHeight:ancestor.blockNo]) {
        if (ancestor.blockNo < checkpointHeight) {
            NSData *canonical = [peer historicalHashAtHeight:ancestor.blockNo];
            if ([ancestor.blockHash isEqual:canonical]) break;
            if (!canonical) {
                // The SPV checkpoint also settles a fork that starts just before it.
                BTBlock *start = ancestor;
                for (NSUInteger depth = suffix.count + 1; depth < BLOCK_DIFFICULTY_INTERVAL; depth++) {
                    BTBlock *older = [self.blockChain getBlock:start.blockPrev];
                    if (!older.isMain) break;
                    start = older;
                }
                [peer refreshMainnetHeadersAfterHeight:tip.blockNo fromHistoricalAncestor:start];
                return NO;
            }
        }
        if (suffix.count >= BLOCK_DIFFICULTY_INTERVAL - 1) return NO;
        [suffix addObject:ancestor];
        ancestor = [self.blockChain getBlock:ancestor.blockPrev];
    }
    if (!ancestor || !ancestor.isMain) return NO;
    if (ancestor.blockNo < checkpointHeight) {
        // The checkpoint commits to the exact historical branch, independent of a stale tip's height.
        if (peer.checkingMainnetHeaders || peer.status != BTPeerStatusConnected) return NO;
        return [self.blockChain rollbackForkFrom:tip to:ancestor];
    }
    NSData *localWork = [peer verifiedWorkAtHeight:ancestor.blockNo];
    NSData *peerWork = [peer verifiedWorkAtHeight:peer.versionLastBlock];
    if (!localWork || !peerWork) return NO;
    for (BTBlock *block in suffix) {
        localWork = [block chainWorkAfter:localWork];
        if (!localWork) return NO;
    }
    if (memcmp(peerWork.bytes, localWork.bytes, 32) <= 0 || peer.checkingMainnetHeaders ||
        peer.status != BTPeerStatusConnected || peer.conflictsWithStrongerChain ||
        ![peer.verifiedTipHash isEqual:verifiedTip]) return NO;
    return [self.blockChain rollbackForkFrom:tip to:ancestor];
#endif
    return YES;
}

- (BTPeer *)bestPeerIn:(NSSet *)peers startingWith:(BTPeer *)best {
    if (best.conflictsWithStrongerChain) best = nil;
    for (BTPeer *p in peers) {
        if (p.status != BTPeerStatusConnected || p.checkingMainnetHeaders || p.conflictsWithStrongerChain) continue;
        if (!best) {
            best = p;
            continue;
        }
        NSComparisonResult work = [p compareChainWork:best];
#if !BITCOIN_TESTNET
        if (work == NSOrderedSame && p != best && ![p.verifiedTipHash isEqual:best.verifiedTipHash]) {
            // Keep the local branch while an equally strong fork remains unresolved.
            if ([p matchesVerifiedHash:self.blockChain.lastBlock.blockHash atHeight:self.lastBlockHeight] ||
                [self hasLocalTipForPeer:p]) best = p;
            continue;
        }
#endif
        if (work == NSOrderedDescending || (work == NSOrderedSame &&
            (p == self.downloadPeer || (best != self.downloadPeer && p.pingTime < best.pingTime))))
            best = p;
    }
    return best;
}

- (NSNumber *)blocksRemainingForSend {
    if (!self.running || self.disconnectingPeers) return nil;
    NSSet *peers = self.connectedPeers;
    BTPeer *best = [self bestPeerIn:peers startingWith:nil];
    uint32_t local = self.lastBlockHeight;
    uint32_t target = best.displayLastBlock;
    BTPeer *departing = self.downloadPeer;
    BOOL pending = self.refreshingStandby || (departing && departing.status == BTPeerStatusDisconnected &&
                   departing.versionLastBlock > local && departing.versionLastBlock > target);
    for (BTPeer *p in peers) {
        if (p.status != BTPeerStatusConnected || !p.checkingMainnetHeaders) continue;
        // A peer keeps its previous proof while checking a new announcement.
        if (!best || [p compareChainWork:best] == NSOrderedDescending ||
            [best matchesVerifiedHash:p.verifiedTipHash atHeight:p.versionLastBlock]) {
            pending = YES;
        }
    }
    if (!best && !pending) return nil;
    if (target > local) return @(target - local);
    return @(pending || ![self hasLocalTipForPeer:best] ? 1 : 0);
}

- (void)peerConnected:(BTPeer *)peer {
    if (!self.running) {
        [peer disconnectPeer];
        return;
    }
    [self.q addOperationWithBlock:^{
        if (!self.running || self.disconnectingPeers || peer.status != BTPeerStatusConnected || peer.checkingMainnetHeaders) return;
        if (peer.feeProbe && ![self admitFeeProbe:peer]) {
            [peer disconnectPeer];
            return;
        }
        BTPeer *current = [self.connectedPeers member:peer];
        if (current && current != peer) return;
        if ((uint64_t)peer.versionLastBlock + 10 < self.lastBlockHeight
#if !BITCOIN_TESTNET
            && [self.blockChain getBlock:peer.verifiedTipHash].isMain
#endif
            ) {
            [self peerAbandon:peer];
            return;
        }
        BTPeer *dPeer = [self bestPeerIn:self.connectedPeers startingWith:peer];
        if (!dPeer) {
            [peer disconnectPeer];
            return;
        }
        DDLogDebug(@"%@:%d connected with lastblock %d", peer.host, peer.peerPort, peer.versionLastBlock);
        self.connectFailure = 0;
        self.reconnectRetry = nil;
        self.reconnectDelay = 0;
        if (!self.connectionEstablished) {
            self.pendingHeightCheck = nil;
            self.suggestedHeight = 0;
            self.connectionEstablished = YES;
            [self sendConnectedChangeNotification];
            // Discovery may have ended before the first handshake completed.
            [self scheduleForegroundRefill];
        }

        if (self.refreshingStandby == peer) self.refreshingStandby = nil;
        [peer connectSucceed];
        BTBlock *previousTip = self.blockChain.lastBlock;
        BOOL chainReady = [self prepareLocalChainForPeer:dPeer];
        // A rollback makes previously confirmed spends pending again. Include
        // their outpoints before requesting blocks from the replacement branch.
        self->_bloomFilter = nil;
        [peer sendFilterLoadMessage:[self peerBloomFilter:peer]];
        if (!chainReady) {
            [dPeer awaitBlockAfterHeight:self.lastBlockHeight];
            return; // wait for more work or a common ancestor; keep the public peer
        }
        if (previousTip != self.blockChain.lastBlock) {
            [[BTAddressManager instance] blockChainChanged];
            [dPeer setSynchronising:NO]; // restart from the retained common ancestor
        }
        BOOL caughtUp = [self hasLocalTipForPeer:dPeer];
        [dPeer saveVerifiedBlock:self.blockChain.lastBlock];
        if (caughtUp) {
            [dPeer recordAcceptedHeight:self.lastBlockHeight];
            // A completed probe can also settle a stale announcement from a secondary peer.
            [peer clearPendingAnnouncement];
            for (BTPeer *p in self.connectedPeers) {
                if (p != dPeer && p != peer && [p compareChainWork:dPeer] != NSOrderedDescending) [p clearPendingAnnouncement];
            }
            if (self.synchronizing && self.downloadPeer == dPeer) {
                [dPeer setSynchronising:NO];
                [self syncStopped:YES];
            }
            if (!self.doneSyncFromSPV) {
                [[NSUserDefaults standardUserDefaults] setBool:YES forKey:BITHERI_DONE_SYNC_FROM_SPV];
                [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
            }
        }
        if (caughtUp || (self.downloadPeer == dPeer && dPeer.synchronising)) {
            if (caughtUp) {
                for (BTTx *tx in [self publishedTransactions]) {
                    if (tx.source > 0 && tx.source <= MAX_PEERS_COUNT) [peer sendInvMessageWithTxHash:tx.txHash];
                }
                [peer sendMemPoolMessage];
                [self tryNextFeePeer];
            }
            return;
        }
        // ensure download peer has send bloom filter
        if (peer.peerAddress != dPeer.peerAddress) {
            [dPeer sendFilterLoadMessage:[self peerBloomFilter:peer]];
        }

        // A refresh on the same download must not start another stall timer.
        BOOL newDownload = !self.synchronizing || self.downloadPeer != dPeer || previousTip != self.blockChain.lastBlock;
        if (self.downloadPeer != dPeer) {
            [self.downloadPeer disconnectForDownloadSwitch];
            self.downloadPeer = dPeer;
            self.refreshingStandby = nil;
        }

        if (self.taskId == UIBackgroundTaskInvalid) { // start a background task for the chain sync
            self.taskId = [[UIApplication sharedApplication] beginBackgroundTaskWithExpirationHandler:^{
                if (self->_taskId != UIBackgroundTaskInvalid) {
                    [[UIApplication sharedApplication] endBackgroundTask:self->_taskId];
                    self->_taskId = UIBackgroundTaskInvalid;
                }
            }];
        }

        if (newDownload) self.lastSyncProgress = [NSDate timeIntervalSinceReferenceDate];
        self.syncStartHeight = self.lastBlockHeight;
        DDLogDebug(@"%@:%d is downloading now", self.downloadPeer.host, self.downloadPeer.peerPort);
        self.synchronizing = YES;
        [self sendSyncProgressNotification];

        if (newDownload) [self scheduleSyncTimeoutAfter:PROTOCOL_TIMEOUT];

        // request just block headers up to a week before earliestKeyTime, and then merkleblocks after that
        if (self.doneSyncFromSPV) {
            [dPeer sendGetBlocksMessageWithLocators:[self.blockChain blockLocatorArray] andHashStop:nil];
        } else {
            [dPeer sendGetHeadersMessageWithLocators:[self.blockChain blockLocatorArray] andHashStop:nil];
        }
        [dPeer setSynchronising:YES];
    }];
}

- (BOOL)canCheckInitialHeight:(BTBlock *)candidate {
    BTBlock *seed = self.blockChain.spvCheckpoint;
    // A reorg can replace the only block after the first sync has already finished.
    if (!self.running || self.disconnectingPeers || self.lastBlockHeight != seed.blockNo ||
        ![seed.blockHash isEqual:candidate.blockHash]) return NO;
    if (self.doneSyncFromSPV) {
        if (candidate.blockNo != seed.blockNo) return NO;
        // A caught-up wallet can lose its last peer without ever assigning a download peer.
        for (BTPeer *peer in self.connectedPeers) {
            if (peer.status == BTPeerStatusConnected) return NO;
        }
    } else if (self.connected) return NO;
    return self.blockChain.getBlockCount == 1;
}

- (void)checkInitialHeightFromPeer:(BTPeer *)peer {
    BTBlock *candidate = peer.suggestedCheckpoint;
    if (self.restoringTip || ![self canCheckInitialHeight:candidate]) return;
    if (self.suggestedHeight != candidate.blockNo) {
        self.suggestedHeight = candidate.blockNo;
        self.reportingPeer = peer.peerAddress;
        return;
    }
    NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (self.reportingPeer == peer.peerAddress || now - self.lastHeightCheck < 60) return;
    self.lastHeightCheck = now;
    self.pendingHeightCheck = candidate;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.pendingHeightCheck == candidate)
            [NSNotificationCenter.defaultCenter postNotificationName:BTPeerManagerCheckSPVHeightNotification
                                                               object:self userInfo:@{@"checkpoint": candidate}];
    });
}

- (void)confirmInitialBlock:(BTBlock *)block forHeightCheck:(BTBlock *)candidate {
    [self.q addOperationWithBlock:^{
        if (self.pendingHeightCheck != candidate || block.blockNo != candidate.blockNo ||
            ![self canCheckInitialHeight:candidate]) return;
        // For a completed wallet only a sibling at the same target can replace the seed.
        if (self.doneSyncFromSPV && (block.blockBits != candidate.blockBits ||
            ![block.blockPrev isEqual:candidate.blockPrev])) return;
        if ([self.blockChain correctInitialBlock:block]) {
            self.pendingHeightCheck = nil;
            self.suggestedHeight = 0;
            // Re-probe from the corrected height without restarting a stopped wallet.
            for (BTPeer *peer in self.connectedPeers) [peer disconnectPeer];
            [self reconnect];
        }
    }];
}

- (void)peer:(BTPeer *)peer disconnectedWithError:(NSError *)error {
    [self.q addOperationWithBlock:^{
        if ([self peerSessionStopped]) return;
        if (peer.feeProbe) {
            if (self.feeProbe == peer) {
                if (peer.lacksBloomSupport) [self deferPeer:peer];
                self.feeProbe = nil;
                [self tryNextFeePeer];
            }
            return;
        }
        // Peer equality uses the IP. A late close must not evict its replacement.
        BTPeer *current = [self.connectedPeers member:peer];
        // A close can already be queued when stop detaches the delegate. A real failure
        // pruned by removeDisconnectedPeers still has this manager as its delegate.
        if (!current && peer.delegate != self) return;
        if (current && current != peer) {
            // Only retire roles held by this instance. The new peer must finish its own handshake.
            if (self.refreshingStandby == peer) self.refreshingStandby = nil;
            if (self.downloadPeer == peer) {
                [peer setSynchronising:NO];
                self.downloadPeer = nil;
                [self endSyncSession:NO];
            }
            return;
        }
        // Both DNS stages share this attempt, even if the second reply outlasts the cooldown.
        if (peer.connectionFailed) [self excludeFailedPeer:peer];
        if (peer.lacksBloomSupport || peer.connectionInterrupted) [self deferPeer:peer];
        if (error == nil) {
            // A local close pruned before stop may arrive after restart, before its replacement.
            if (peer.closedForDownloadSwitch && !peer.connectionFailed) [self removeConnectedPeer:peer];
            else if (current || peer.connectionFailed) [self peerNetworkError:peer];
        } else if ([error.domain isEqual:@"bitheri"] && error.code == ERR_PEER_TIMEOUT_CODE) {
            if (peer.peerConnectedCnt > MAX_FAILED_COUNT) {
                // Failed too many times, we don't want to play with it any more.
                [self peerAbandon:peer];
            } else {
                [self peerNetworkError:peer];
//                [peer connectFail];
            }
//        [self peerNetworkError:peer]; // if it's protocol error other than timeout, the peer isn't following the rules
        } else { // timeout or some non-protocol related network error
            [peer connectError];
            [self removeConnectedPeer:peer];
            self.connectFailure++;
        }

        for (NSData *txHash in self.txRelays.allKeys) {
            [self.txRelays[txHash] removeObject:peer];
        }

        BOOL wasDownloading = self.downloadPeer == peer;
#if !BITCOIN_TESTNET
        if (peer.suggestedCheckpoint) [self checkInitialHeightFromPeer:peer];
        // A failed standby has no download role yet. Carry its refresh over to the next peer.
        BOOL retryRefresh = self.refreshingStandby == peer;
        if (self.running && (wasDownloading || retryRefresh)) {
            BTPeer *alternate = [self bestPeerIn:self.connectedPeers startingWith:nil];
            if (retryRefresh || (alternate && peer.versionLastBlock > self.lastBlockHeight &&
                    alternate.versionLastBlock < peer.versionLastBlock)) {
                self.refreshingStandby = alternate;
                [alternate refreshMainnetHeadersAfterHeight:self.lastBlockHeight];
            } else if (alternate) {
                [self peerConnected:alternate];
            }
        }
#endif
        if (wasDownloading) {
            [self.downloadPeer setSynchronising:NO];
            self.downloadPeer = nil;
            [self syncStopped:NO];
        }

        if (self.connectionEstablished && !self.connected) {
            self.connectionEstablished = NO;
            [self sendConnectedChangeNotification];
        }
        if (!self.running || self.disconnectingPeers || self.reconnectRetry) return;
        if (self.connectFailure >= MAX_CONNECT_FAILURE_COUNT) {
            if (self.connected) {
                [self scheduleForegroundRefill];
                return;
            }
            [self scheduleReconnectWithError:error];
        } else {
            [self reconnect];
        }
    }];
}

- (void)peer:(BTPeer *)peer relayedPeers:(NSArray *)peers {
    if (!self.running)
        return;
    DDLogDebug(@"%@:%d relayed %d peer(s)", peer.host, peer.peerPort, (int) peers.count);
    // will add relay peer in future, for now only use dns peer
//    if ([peers count] > MAX_PEERS_COUNT) {
//        peers = [peers subarrayWithRange:NSMakeRange(0, MAX_PEERS_COUNT)];
//    }
//    [self addRelayedPeers:peers];
}

- (void)peer:(BTPeer *)peer relayedTransaction:(BTTx *)transaction confirmed:(BOOL) confirmed{
    if (!self.running)
        return;

    [self.q addOperationWithBlock:^{
        [self registerTransaction:transaction fromPeer:peer confirmed:confirmed];
    }];
}

// Runs on the peer manager queue, before the accepted block confirms its transactions.
- (BOOL)registerTransaction:(BTTx *)transaction fromPeer:(BTPeer *)peer confirmed:(BOOL)confirmed {
    BOOL writeFailed = NO;
    BOOL isRel = [[BTAddressManager instance] registerTx:transaction withTxNotificationType:txReceive confirmed:confirmed writeFailed:&writeFailed];
    if (writeFailed) return NO;

    if (isRel) {
        BOOL isAlreadyInDb = [[BTTxProvider instance] isExist:transaction.txHash];
        @synchronized (self.publishedTx) {
            if (!self.publishedTx[transaction.txHash]) self.publishedTx[transaction.txHash] = transaction;
        }

        // keep track of how many peers relay a tx, this indicates how likely it is to be confirmed in future blocks
        if (!self.txRelays[transaction.txHash])
            self.txRelays[transaction.txHash] = [NSMutableSet set];

        NSUInteger count = ((NSMutableSet *) self.txRelays[transaction.txHash]).count;
        [self.txRelays[transaction.txHash] addObject:peer];
        if (((NSMutableSet *) self.txRelays[transaction.txHash]).count > count) {
            [transaction sawByPeer];
        }

        if (!isAlreadyInDb) {
            _bloomFilter = nil; // reset the filter so a new one will be created with the new wallet addresses

            for (BTPeer *p in self.connectedPeers) {
                [p sendFilterLoadMessage:self.bloomFilter.data];
            }
        }
        // after adding addresses to the filter, re-request upcoming blocks that were requested using the old one
        [self.downloadPeer refetchBlocksFrom:[BTBlockChain instance].lastBlock.blockHash];
    }
    return YES;
}

- (BOOL)registerMatchesInBlock:(BTBlock *)block fromPeer:(BTPeer *)peer {
    for (BTTx *tx in block.matchedTransactions) {
        if (![self registerTransaction:tx fromPeer:peer confirmed:YES]) return NO;
    }
    block.matchedTransactions = nil;
    return YES;
}

// Check at the height derived from the local parent, before changing wallet state.
- (BOOL)verifyRelayedBlocks:(NSArray *)blocks fromPeer:(BTPeer *)peer {
    if (peer.status != BTPeerStatusConnected || peer.checkingMainnetHeaders) return NO;
#if !BITCOIN_TESTNET
    if (peer.conflictsWithStrongerChain) return NO;
    BTPeer *best = [self bestPeerIn:self.connectedPeers startingWith:peer];
    if (!best) return NO;
    BTBlock *parent = self.blockChain.lastBlock;
    uint32_t height = parent.blockNo;
    uint32_t checkpointHeight = BTBlockChain.instance.spvCheckpoint.blockNo;
    if (!checkpointHeight) return NO;
    if (height >= checkpointHeight && ![best matchesVerifiedHash:parent.blockHash atHeight:height] &&
        ![self hasLocalTipForPeer:best]) return NO;
    BTBlock *localTip = parent;
    NSData *parentHash = parent.blockHash;
    for (BTBlock *block in blocks) {
        if (![block.blockPrev isEqual:parentHash]) {
            parent = [self.blockChain getBlock:block.blockPrev];
            if (parent) {
                height = parent.blockNo;
            } else {
                // A refetched main-chain block may be the oldest retained header.
                BTBlock *known = [self.blockChain getBlock:block.blockHash];
                if (!known.isMain || !known.blockNo) {
                    [peer recheckAnnouncedBlockAfterHeight:self.lastBlockHeight];
                    return NO;
                }
                height = known.blockNo - 1;
            }
            parentHash = block.blockPrev;
        }
        if (height + 1 < checkpointHeight) {
            NSData *expected = [peer historicalHashAtHeight:height + 1] ?: [best historicalHashAtHeight:height + 1];
            if (!expected) {
                if (peer == self.downloadPeer) {
                    BTBlock *start = [self.blockChain getBlock:parentHash];
                    if (!start.isMain) start = [self.blockChain getBlock:block.blockHash];
                    if (!start.isMain) start = localTip; // the batch may cross the end of the proved window
                    if (start.isMain && start.blockNo < checkpointHeight)
                        [peer refreshMainnetHeadersAfterHeight:localTip.blockNo fromHistoricalAncestor:start];
                }
                return NO;
            }
            if (![block matchesHistoricalHash:expected atHeight:height + 1]) {
                [peer disconnectForFailure];
                return NO;
            }
        }
        if (height < checkpointHeight && height < localTip.blockNo &&
            ![self.blockChain getBlock:block.blockHash].isMain) {
            // A normal download may first encounter the replacement in either headers or filtered blocks.
            BTBlock *common = [self.blockChain getBlock:parentHash];
            if (peer == self.downloadPeer && common.isMain && localTip.blockNo - height < BLOCK_DIFFICULTY_INTERVAL)
                [peer refreshMainnetHeadersAfterHeight:localTip.blockNo fromHistoricalAncestor:common];
            return NO;
        }
        if ((height >= checkpointHeight && ![peer matchesVerifiedHash:parentHash atHeight:height]) ||
            (height + 1 >= checkpointHeight && ![peer matchesVerifiedHash:block.blockHash atHeight:height + 1])) {
            [peer recheckAnnouncedBlockAfterHeight:self.lastBlockHeight];
            return NO;
        }
        if (best != peer && height + 1 >= checkpointHeight &&
            ![best matchesVerifiedHash:block.blockHash atHeight:height + 1]) return NO;
        parentHash = block.blockHash;
        height++;
    }
    // Another peer can finish its proof while this batch is being checked.
    if (peer.conflictsWithStrongerChain) return NO;
#endif
    return YES;
}

- (void)peer:(BTPeer *)peer relayedHeaders:(NSArray *)headers {
    if (!self.running || self.doneSyncFromSPV || peer != self.downloadPeer || !headers.count) return;

    [self.q addOperationWithBlock:^{
        // Once the wallet needs filtered blocks, a late headers reply must not skip transaction matches.
        if (!self.running || self.doneSyncFromSPV || peer != self.downloadPeer) return;
        if (![self verifyRelayedBlocks:headers fromPeer:peer]) return;
        uint32_t oldLastBlockNo = self.lastBlockHeight;
        int relayedCount = [self.blockChain relayedBlockHeadersForMainChain:headers];
        if (relayedCount < 0) {
            [peer disconnectPeer];
            return;
        }
        if (relayedCount == headers.count) {
            if (self.lastBlockHeight != oldLastBlockNo) {
                self.lastSyncProgress = [NSDate timeIntervalSinceReferenceDate];
                [peer resetRelayChecks];
            }
            [peer recordAcceptedBlocks:headers atHeight:self.lastBlockHeight];
            [peer saveVerifiedBlock:self.blockChain.lastBlock];
            [[BTAddressManager instance] blockChainChanged];
            DDLogDebug(@"%@:%d relay %d block headers OK, last block No.%d, total block:%d", peer.host, peer.peerPort, relayedCount, [BTBlockChain instance].lastBlock.blockNo, [[BTBlockChain instance] getBlockCount]);
        } else {
            [self peerAbandon:peer];
            DDLogDebug(@"%@:%d relay %d/%d block headers. drop this peer", peer.host, peer.peerPort, relayedCount, headers.count);
        }
        [self sendSyncProgressNotification];

        if (peer == self.downloadPeer && [self hasLocalTipForPeer:peer]) {
            [self.downloadPeer setSynchronising:NO];
            [self syncStopped:YES];
            [peer sendGetAddrMessage];

            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self.doneSyncFromSPV) {
                    NSUserDefaults *userDefaults = [NSUserDefaults standardUserDefaults];
                    [userDefaults setBool:YES forKey:BITHERI_DONE_SYNC_FROM_SPV];
                    [userDefaults synchronize];
                    [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
                } else {
                    [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerSyncFinishedNotification object:nil];
                }
            });
        } else if (![self peerSessionStopped] && relayedCount == headers.count && peer == self.downloadPeer && peer.synchronising &&
                   !peer.checkingMainnetHeaders && !self.doneSyncFromSPV) {
            // Keep at most one wallet batch in flight while SQLite catches up.
            BTBlock *first = headers.firstObject, *last = headers.lastObject;
            [peer sendGetHeadersMessageWithLocators:@[last.blockHash, first.blockHash] andHashStop:nil];
        }

        if (oldLastBlockNo != self.lastBlockHeight) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerLastBlockChangedNotification object:nil];
            });
        }
    }];
}

- (void)peer:(BTPeer *)peer relayedBlock:(BTBlock *)block {
    if (!self.running)
        return;

    [self.q addOperationWithBlock:^{
        // track the observed bloom filter false positive rate using a low pass filter to smooth out variance
        if (peer == self.downloadPeer && block.totalTransactions > 0) {
            // 1% low pass filter, also weights each block by total transactions, using 400 tx per block as typical
            self.filterFpRate = self.filterFpRate * (1.0 - 0.01 * block.totalTransactions / 400) + 0.01 * block.txHashes.count / 400;

            // todo: do not check bloom filter now. may be it's useful
//        if (self.filterFpRate > BLOOM_DEFAULT_FALSEPOSITIVE_RATE*10.0) { // false positive rate sanity check
//            DDLogDebug(@"%@:%d bloom filter false positive rate too high after %d blocks, disconnecting...", peer.host,
//                  peer.port, self.lastBlockHeight - self.filterUpdateHeight);
//            [self.downloadPeer disconnect];
//        }
        }

        if (![self verifyRelayedBlocks:@[block] fromPeer:peer]) return;
        NSData *oldLastHash = self.blockChain.lastBlock.blockHash;

        [self.blockChain relayedBlock:block registerMatches:^BOOL(BTBlock *b) {
            return [self registerMatchesInBlock:b fromPeer:peer];
        } withResult:^(BTBlock *b, NSInteger result) {
            if (result < 0) {
                [peer disconnectPeer]; // Retry from the stored tip after a local write failure.
            } else if (result > 0) {
                if (![self.blockChain.lastBlock.blockHash isEqual:oldLastHash]) {
                    if (peer == self.downloadPeer) self.lastSyncProgress = [NSDate timeIntervalSinceReferenceDate];
                    [peer resetRelayChecks];
                }
                [peer recordAcceptedBlocks:@[b] atHeight:self.lastBlockHeight];
                [peer saveVerifiedBlock:self.blockChain.lastBlock];
                if ((b.blockNo % 500) == 0 || b.txHashes.count > 0 || b.blockNo > peer.versionLastBlock) {
                    DDLogDebug(@"%@:%d relayed block at height %d, false positive rate: %f", peer.host, peer.peerPort, b.blockNo, self.filterFpRate);
                }
                [self setBlockHeight:b.blockNo forTxHashes:b.txHashes];
                [[BTAddressManager instance] blockChainChanged];
            } else {
                DDLogDebug(@"%@:%d relayed block with invalid difficulty target %x, blockHash: %@", peer.host, peer.peerPort,
                        b.blockBits, b.blockHash);
                [self peerAbandon:peer];
            }
        }];
        [self sendSyncProgressNotification];

        if (peer == self.downloadPeer && block == self.blockChain.lastBlock && [self hasLocalTipForPeer:peer]) { // chain download is complete
            [self.downloadPeer setSynchronising:NO];
            [self syncStopped:YES];
            [peer sendGetAddrMessage]; // request a list of other bitcoin peers

            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self.doneSyncFromSPV) {
                    NSUserDefaults *userDefaults = [NSUserDefaults standardUserDefaults];
                    [userDefaults setBool:YES forKey:BITHERI_DONE_SYNC_FROM_SPV];
                    [userDefaults synchronize];
                    [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
                } else {
                    [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerSyncFinishedNotification object:nil];
                }
            });
        }

        // check if the next block was received as an orphan
        if (block == self.blockChain.lastBlock && self.blockChain.singleBlocks[block.blockHash]) {
            BTBlock *b = self.blockChain.singleBlocks[block.blockHash];

            [self.blockChain.singleBlocks removeObjectForKey:block.blockHash];
            [self peer:peer relayedBlock:b];
        }

        if (!self.synchronizing && ![self.blockChain.lastBlock.blockHash isEqualToData:oldLastHash]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerLastBlockChangedNotification object:nil];
            });
        }
    }];
}

- (void)peer:(BTPeer *)peer relayedBlocks:(NSArray *)blocks; {
    blocks = [NSArray arrayWithArray:blocks];
    if (!self.running)
        return;
    if (peer != self.downloadPeer) return;

    [self.q addOperationWithBlock:^{
        if (!self.running || peer != self.downloadPeer) return;
        // track the observed bloom filter false positive rate using a low pass filter to smooth out variance
        for (BTBlock *block in blocks) {
            if (block.totalTransactions > 0) {
                // 1% low pass filter, also weights each block by total transactions, using 400 tx per block as typical
                self.filterFpRate = self.filterFpRate * (1.0 - 0.01 * block.totalTransactions / 400) + 0.01 * block.txHashes.count / 400;

                // todo: do not check bloom filter now. may be it's useful
//        if (self.filterFpRate > BLOOM_DEFAULT_FALSEPOSITIVE_RATE*10.0) { // false positive rate sanity check
//            DDLogDebug(@"%@:%d bloom filter false positive rate too high after %d blocks, disconnecting...", peer.host,
//                  peer.port, self.lastBlockHeight - self.filterUpdateHeight);
//            [self.downloadPeer disconnect];
//        }
            }
        }

        if (![self verifyRelayedBlocks:blocks fromPeer:peer]) return;
        NSData *oldTip = self.blockChain.lastBlock.blockHash;
        int relayedCnt = [self.blockChain relayedBlocks:blocks registerMatches:^BOOL(BTBlock *b) {
            return [self registerMatchesInBlock:b fromPeer:peer];
        }];
        if (relayedCnt > 0) {
            if (![self.blockChain.lastBlock.blockHash isEqual:oldTip]) {
                self.lastSyncProgress = [NSDate timeIntervalSinceReferenceDate];
                [peer resetRelayChecks];
            }
            [peer recordAcceptedBlocks:blocks atHeight:self.lastBlockHeight];
            [self removeConfirmedTransactionsInBlocks:blocks];
            [peer saveVerifiedBlock:self.blockChain.lastBlock];
            DDLogDebug(@"%@:%d relayed block at height %d, false positive rate: %f", peer.host, peer.peerPort, self.lastBlockHeight, self.filterFpRate);
            [self sendSyncProgressNotification];
            [[BTAddressManager instance] blockChainChanged];
            if (self.synchronizing && peer == self.downloadPeer && [self hasLocalTipForPeer:peer]) {
                [self.downloadPeer setSynchronising:NO];
                [self syncStopped:YES];
                [peer sendGetAddrMessage]; // request a list of other bitcoin peers

                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerSyncFinishedNotification object:nil];
                });
            }

            // check if the next block was received as an orphan
            if (self.blockChain.singleBlocks[self.blockChain.lastBlock.blockHash]) {
                BTBlock *b = self.blockChain.singleBlocks[self.blockChain.lastBlock.blockHash];

                [self.blockChain.singleBlocks removeObjectForKey:self.blockChain.lastBlock.blockHash];
                [self peer:peer relayedBlock:b];
            }

            if (![self.blockChain.lastBlock.blockHash isEqual:oldTip]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerLastBlockChangedNotification object:nil];
                });
            }
        } else if (relayedCnt < 0) {
            [peer disconnectPeer];
        } else {
            DDLogDebug(@"%@:%d relayed blocks failed", peer.host, peer.peerPort);
            [self peerAbandon:peer];
        }
    }];
}

- (BTTx *)peer:(BTPeer *)peer requestedTransaction:(NSData *)txHash {
    if (!self.running)
        return nil;
    BTTx *tx = [self publishedTransactionForHash:txHash];

    // Cached HD receipts may have only wallet outputs. Use the stored transaction
    // itself because the monitored account may not have loaded yet on restart.
    if (tx && tx.source == 0) {
        for (BTIn *input in tx.ins) {
            if (![input.inSignature isKindOfClass:NSData.class] || input.prevTxHash.length != 32) return nil;
        }
        for (BTOut *out in tx.outs) {
            if (out.hdAccountId <= 0) continue;
            if (![tx.toSegwitTxHashData.SHA256_2 isEqualToData:txHash]) return nil;
            break;
        }
    }

    if (tx) {
        // refresh bloom filter
        _bloomFilter = nil;
        [self.q addOperationWithBlock:^{
            if (!self.running || self.disconnectingPeers || [self.connectedPeers member:peer] != peer ||
                    [self publishedTransactionForHash:txHash] != tx) return;
            if ([self.publishTimeouts[txHash] containsObject:peer]) [self.publishTimeouts removeObjectForKey:txHash];
            if (!self.txRelays[txHash]) {
                self.txRelays[txHash] = [NSMutableSet set];
            }
            NSUInteger count = ((NSMutableSet *) self.txRelays[txHash]).count;
            [self.txRelays[txHash] addObject:peer];
            if (((NSMutableSet *) self.txRelays[txHash]).count > count) {
                [tx sawByPeer];
            }

        }];
    }
    return tx;
}

- (NSData *)peerBloomFilter:(BTPeer *)peer {
    self.filterFpRate = self.bloomFilter.falsePositiveRate;
    self.filterUpdateHeight = self.lastBlockHeight;
    return self.bloomFilter.data;
}

- (void)sendPeerCountChangeNotification:(int)peerNum; {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerPeerStateNotification
                                                            object:@{@"num_peers" : @(peerNum)}];
    });
}

- (void)sendConnectedChangeNotification; {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:BTPeerManagerConnectedChangedNotification
                                                            object:@{@"connected" : @(self.connected)}];
        DDLogDebug(@"peer manager availability changed to %d", self.connected);
    });
}

- (void)maxPeerCountWithCompletion:(void (^)(int maxPeerCount))completion {
    if ([NSThread isMainThread]) {
        [self maxPeerCountHandleWithCompletion:completion];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self maxPeerCountHandleWithCompletion:completion];
        });
    }
}

- (void)maxPeerCountHandleWithCompletion:(void (^)(int maxPeerCount))completion {
    UIApplicationState state = [UIApplication sharedApplication].applicationState;
    self.appState = state;
    if (completion) {
        int maxPeerCount = state == UIApplicationStateBackground
                ? [BTSettings instance].maxBackgroundPeerConnections
                : [BTSettings instance].maxPeerConnections;
        completion(maxPeerCount);
    }
}


@end
