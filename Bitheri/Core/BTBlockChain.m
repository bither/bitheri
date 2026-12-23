//
//  BTBlockChain.m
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

#import "BTBlockChain.h"
#import "BTBlockProvider.h"
#import "BTTxProvider.h"
#import "BTSettings.h"
#import "BTPeer.h"
#import "NSData+Bitcoin.h"
#import "NSMutableData+Bitcoin.h"

static NSString *const checkpointKey = @"bitheri.mainnet.spvCheckpoint.v1";
// Height + header, optionally followed by the verified restore height and hash, then a checksum.
static const NSUInteger checkpointSize = 4 + 80;
static const NSUInteger restoreTipSize = 4 + 32;

@interface BTBlockChain ()

@property(nonatomic, strong) BTBlock *lastOrphan;
@property(atomic, strong, readwrite) BTBlock *spvCheckpoint;
@property(atomic, readwrite) BOOL restoredAtCheckpoint;
@property(nonatomic) BOOL cleanedOldBlocks;

@end

@implementation BTBlockChain

+ (instancetype)instance {
    static BTBlockChain *blockChain = nil;
    static dispatch_once_t once;

    dispatch_once(&once, ^{
        blockChain = [[BTBlockChain alloc] init];
    });
    return blockChain;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;

    _singleBlocks = [NSMutableDictionary new];
    _lastBlock = [[BTBlockProvider instance] getLastBlock];
    _lastOrphan = [[BTBlockProvider instance] getLastOrphanBlock];

#if !BITCOIN_TESTNET
    // Keep the API starting header even after SQLite prunes that difficulty period.
    NSData *record = [NSUserDefaults.standardUserDefaults dataForKey:checkpointKey];
    BOOL hasRestoreTip = record.length == checkpointSize + restoreTipSize + 32;
    NSUInteger size = hasRestoreTip ? checkpointSize + restoreTipSize : checkpointSize;
    if (_lastBlock && record.length == size + 32 && [[record subdataWithRange:NSMakeRange(0, size)].SHA256_2
                                               isEqual:[record subdataWithRange:NSMakeRange(size, 32)]]) {
        BTBlock *seed = [BTBlock blockWithMessage:[record subdataWithRange:NSMakeRange(4, 80)]];
        seed.blockNo = [record UInt32AtOffset:0];
        if ([BTBlockChain isValidSPVBlock:seed]) {
            BTBlock *stored = [[BTBlockProvider instance] getMainChainBlock:seed.blockHash];
            // A restored wallet may still be catching up to the API checkpoint.
            BOOL outsideHistory = !stored && !hasRestoreTip && (seed.blockNo > _lastBlock.blockNo ||
                    _lastBlock.blockNo - seed.blockNo >= 2 * BLOCK_DIFFICULTY_INTERVAL);
            BOOL restored = !stored && hasRestoreTip && [self matchesRestoredTipInRecord:record checkpoint:seed];
            if (outsideHistory || restored || (stored.blockNo == seed.blockNo && [stored.toDataWithHash isEqual:seed.toDataWithHash])) {
                _spvCheckpoint = seed;
                _restoredAtCheckpoint = hasRestoreTip && [record UInt32AtOffset:checkpointSize] == seed.blockNo &&
                        [[record subdataWithRange:NSMakeRange(checkpointSize + 4, 32)] isEqual:seed.blockHash];
            }
        }
    }
#endif
    return self;
}

- (BOOL)restoreMissingTipFromChain:(BTBlockChain *)stored {
    // No database calls or callbacks while holding the chain lock.
    if (!stored.lastBlock) return NO;
    @synchronized (self) {
        if (_lastBlock) return NO;
        _lastOrphan = stored->_lastOrphan;
        _restoredAtCheckpoint = stored->_restoredAtCheckpoint;
        _spvCheckpoint = stored->_spvCheckpoint;
        _lastBlock = stored->_lastBlock;
        return YES;
    }
}

// Only a partial backup lacks a local boundary. Check the proven tip and any blocks
// appended since then, without inserting a disconnected block into the wallet.
- (BOOL)matchesRestoredTipInRecord:(NSData *)record checkpoint:(BTBlock *)seed {
    uint32_t height = [record UInt32AtOffset:checkpointSize];
    if (height <= seed.blockNo || height > _lastBlock.blockNo ||
        _lastBlock.blockNo - seed.blockNo >= 2 * BLOCK_DIFFICULTY_INTERVAL ||
        [[BTBlockProvider instance] getSPVBlockForHeight:_lastBlock.blockNo]) return NO;

    NSData *expected = [record subdataWithRange:NSMakeRange(checkpointSize + 4, 32)];
    NSUInteger count = _lastBlock.blockNo - height + 1;
    NSArray *blocks = [self getBlocksWithLimit:count];
    if (blocks.count != count) return NO;
    BTBlock *previous = nil;
    for (BTBlock *block in blocks.reverseObjectEnumerator) @autoreleasepool {
        if (block.blockNo != height++ || block.blockPrev.length != 32 || block.blockRoot.length != 32 ||
            ![block.toDataWithHash.SHA256_2 isEqual:block.blockHash] || !block.valid) return NO;
        // A new difficulty boundary would have been found in SQLite above.
        if (!previous && ![block.blockHash isEqual:expected]) return NO;
        if (previous && (![block.blockPrev isEqual:previous.blockHash] || block.blockBits != previous.blockBits)) return NO;
        previous = block;
    }
    return [previous.blockHash isEqual:_lastBlock.blockHash];
}

- (NSDictionary *)getMainChainFromBlocks:(NSArray *)blocks; {
    // this method can re compute the main chain which not need now.
    NSMutableDictionary *prevDict = [NSMutableDictionary new];
    NSMutableDictionary *blockDict = [NSMutableDictionary new];
    for (BTBlock *block in blocks) {
        prevDict[block.blockPrev] = block;
        blockDict[block.blockHash] = block;
    }

    NSMutableArray *ends = [NSMutableArray new];
    for (BTBlock *block in blocks) {
        if (prevDict[block.blockHash] == nil) {
            [ends addObject:block];
        }
    }
    NSDictionary *mainChain = nil;
    NSMutableDictionary *chain = nil;
    BTBlock *lastBlock = nil;
    int maxLength = 0;
    for (BTBlock *block in ends) {
        chain = [NSMutableDictionary new];
        int len = 0;
        BTBlock *b = block;
        while (b != nil) {
            chain[b.blockHash] = block;
//            b = prevDict[b.blockHash];
            b = blockDict[b.blockPrev];
            len += 1;
        }
        if (lastBlock == nil) {
            mainChain = chain;
            maxLength = len;
        } else if (len > maxLength) {
            lastBlock = block;
            mainChain = chain;
            maxLength = len;
        }
    }

    if (mainChain == nil) {
        mainChain = [NSMutableDictionary new];
    }
    return mainChain;
}

- (void)addBlock:(BTBlock *)block {
    [[BTBlockProvider instance] addBlock:block];
}

- (BOOL)isExist:(NSData *)blockHash; {
    return [[BTBlockProvider instance] isExist:blockHash];
}

- (BTBlock *)getBlock:(NSData *)blockHash; {
    return [[BTBlockProvider instance] getBlock:blockHash];
}

- (BTBlock *)getMainChainBlock:(NSData *)blockHash; {
    return [[BTBlockProvider instance] getMainChainBlock:blockHash];
}

- (BTBlock *)getOrphanBlockByPrevHash:(NSData *)prevHash; {
    return [[BTBlockProvider instance] getOrphanBlockByPrevHash:prevHash];
}

- (int)getBlockCount {
    return [[BTBlockProvider instance] getBlockCount];
}

- (NSTimeInterval)transitionTimeForBlock:(BTBlock *)block inBatch:(NSArray *)batch index:(NSUInteger)index {
    if (block.blockNo % BLOCK_DIFFICULTY_INTERVAL != 0) return 0;
    if (index >= BLOCK_DIFFICULTY_INTERVAL) return [batch[index - BLOCK_DIFFICULTY_INTERVAL] blockTime];
    // The first block links to persisted history. Later blocks in this batch are still in memory.
    BTBlock *ancestor = index ? batch[0] : block;
    for (NSUInteger i = index; ancestor && i < BLOCK_DIFFICULTY_INTERVAL; i++) {
        NSData *parent = ancestor.blockPrev;
        ancestor = [self getBlock:parent];
        if (!ancestor) {
            // A verified backup can start partway through the checkpoint's difficulty period.
            BTBlock *checkpoint = self.spvCheckpoint;
            if (checkpoint.blockNo + BLOCK_DIFFICULTY_INTERVAL == block.blockNo &&
                (i + 1 < BLOCK_DIFFICULTY_INTERVAL || [parent isEqual:checkpoint.blockHash]) &&
                [BTBlockChain isValidSPVBlock:checkpoint]) return checkpoint.blockTime;
#if !BITCOIN_TESTNET
            // The six-confirmation checkpoint may predate the restored tip's period.
            // Keep the normal difficulty check, using only the matching peer proof.
            if (checkpoint && block.blockNo > checkpoint.blockNo + BLOCK_DIFFICULTY_INTERVAL)
                return [BTPeer verifiedTransitionTimeForBlock:block checkpoint:checkpoint];
#endif
        }
    }
    return ancestor.blockTime;
}

- (BTBlock *)getSameParent:(BTBlock *)block1 with:(BTBlock *)block2; {
    BTBlock *b = block1, *b2 = block2;

    // walk back to where the fork joins the main chain
    while (b && b2 && ![b.blockHash isEqual:b2.blockHash]) {
        b = [self getBlock:b.blockPrev];
        if (b.blockNo < b2.blockNo)
            b2 = [self getBlock:b2.blockPrev];
    }
    return b;
}

+ (BOOL)isValidSPVBlock:(BTBlock *)block {
    if (!block || !block.blockNo || block.blockNo >= BLOCK_UNKNOWN_HEIGHT ||
        block.blockNo % BLOCK_DIFFICULTY_INTERVAL || block.blockPrev.length != 32 || block.blockRoot.length != 32 ||
        ![block.toDataWithHash.SHA256_2 isEqual:block.blockHash]) return NO;
#if !BITCOIN_TESTNET
    return block.valid;
#else
    return YES;
#endif
}

- (void)saveSPVCheckpoint:(BTBlock *)block verifiedTip:(BTBlock *)tip {
    NSMutableData *record = [NSMutableData data];
    [record appendUInt32:block.blockNo];
    [record appendData:block.toDataWithHash];
    // A verified one-block restore and a newly inserted seed otherwise look identical on restart.
    BOOL atBoundary = tip.blockNo == block.blockNo && [tip.blockHash isEqual:block.blockHash];
    if (atBoundary || (tip.blockNo > block.blockNo && tip.blockNo - block.blockNo < 2 * BLOCK_DIFFICULTY_INTERVAL)) {
        [record appendUInt32:tip.blockNo];
        [record appendData:tip.blockHash];
    }
    [record appendData:record.SHA256_2];
    [NSUserDefaults.standardUserDefaults setObject:record forKey:checkpointKey];
    self.restoredAtCheckpoint = atBoundary;
    self.spvCheckpoint = block;
}

- (BOOL)useSPVCheckpoint:(BTBlock *)block {
    return [self useSPVCheckpoint:block forVerifiedTip:nil];
}

- (BOOL)useSPVCheckpoint:(BTBlock *)block forVerifiedTip:(BTBlock *)tip {
    if (![BTBlockChain isValidSPVBlock:block]) return NO;
    @synchronized (self) {
        if (tip && (!tip.isMain || tip.blockNo != _lastBlock.blockNo || tip.blockHash.length != 32 ||
                    ![tip.blockHash isEqual:_lastBlock.blockHash])) return NO;
        if (self.spvCheckpoint) {
            return self.spvCheckpoint.blockNo == block.blockNo && [self.spvCheckpoint.blockHash isEqual:block.blockHash];
        }
        [self saveSPVCheckpoint:block verifiedTip:tip];
        return YES;
    }
}

- (BOOL)correctInitialBlock:(BTBlock *)confirmed {
    if (![BTBlockChain isValidSPVBlock:confirmed]) return NO;
    @synchronized (self) {
        BTBlock *seed = self.spvCheckpoint;
        // Correct either the height of the original header or the header at that same height.
        BOOL sameHeight = seed.blockNo == confirmed.blockNo;
        BOOL sameHash = [seed.blockHash isEqual:confirmed.blockHash];
        if (sameHeight == sameHash || _lastBlock.blockNo != seed.blockNo ||
            ![_lastBlock.blockHash isEqual:seed.blockHash] ||
            ![[BTBlockProvider instance] replaceInitialBlock:seed withBlock:confirmed]) return NO;
        confirmed.isMain = YES;
        _lastBlock = confirmed;
        [self saveSPVCheckpoint:confirmed verifiedTip:nil];
        return YES;
    }
}

- (BOOL)addSPVBlock:(BTBlock *)block {
    if (![BTBlockChain isValidSPVBlock:block]) return NO;
    BTBlock *seed = [BTBlock blockWithMessage:block.toDataWithHash];
    seed.blockNo = block.blockNo;
    seed.isMain = YES;
    @synchronized (self) {
        BTBlockProvider *provider = [BTBlockProvider instance];
        if ([provider insertInitialBlock:seed]) {
#if !BITCOIN_TESTNET
            [self useSPVCheckpoint:seed];
#endif
            _lastBlock = seed;
            return YES;
        }
        // A previous launch may have committed the seed before setting the completion flag.
        BTBlock *stored = [provider getMainChainBlock:seed.blockHash];
        if (!stored || stored.blockNo != seed.blockNo || ![stored.toDataWithHash isEqual:seed.toDataWithHash]) return NO;
        if (!self.lastBlock) _lastBlock = [provider getLastBlock];
#if !BITCOIN_TESTNET
        if (self.lastBlock && !self.spvCheckpoint) [self useSPVCheckpoint:seed];
#endif
        return self.lastBlock != nil;
    }
}

- (void)forkMainChainFrom:(BTBlock *)forkStartBlock andLast:(BTBlock *)lastBlock; {
    BTBlock *b = self.lastBlock;
    BTBlock *next = lastBlock;
    while (![b.blockHash isEqualToData:forkStartBlock.blockHash]) {
        next = [self getOrphanBlockByPrevHash:b.blockPrev];

        [[BTBlockProvider instance] updateBlock:b.blockHash withIsMain:NO];
        b = [self getMainChainBlock:b.blockPrev];
        _lastBlock = b;
    }
    b = next;
    [[BTBlockProvider instance] updateBlock:next.blockHash withIsMain:YES];
    _lastBlock = next;
    while (![b.blockHash isEqualToData:lastBlock.blockPrev]) {
        [[BTBlockProvider instance] updateBlock:b.blockHash withIsMain:YES];
        _lastBlock = b;
        b = [self getOrphanBlockByPrevHash:b.blockHash];
    }
    lastBlock.isMain = YES;
    [self addBlock:lastBlock];
    _lastBlock = lastBlock;
}

- (void)addOrphan:(BTBlock *)block; {
    [self addBlock:block];
    block.isMain = NO;
    self.lastOrphan = block;
}

- (void)relayedBlock:(BTBlock *)block withCallback:(void (^)(BTBlock *b, BOOL isConfirm))callback {
    [self relayedBlock:block registerMatches:nil withResult:^(BTBlock *b, NSInteger result) {
        callback(b, result > 0);
    }];
}

- (void)relayedBlock:(BTBlock *)block registerMatches:(BOOL (^)(BTBlock *block))registerMatches
          withResult:(void (^)(BTBlock *block, NSInteger result))callback {
    if ([block.blockPrev isEqual:self.lastBlock.blockHash] || [self getBlock:block.blockHash].isMain) {
        int result = [self relayedBlocks:@[block] registerMatches:registerMatches];
        callback(block, result);
        return;
    }
    BTBlock *prev = [self getBlock:block.blockPrev];

    if (!prev) {
        // block is an orphan
        DDLogDebug(@"orphan block %@, previous %@, last block is %@, height %d", block.blockHash, block.blockPrev, self.lastBlock.blockHash, self.lastBlock.blockNo);

        // ignore orphans older than one week ago
        if (block.blockTime - NSTimeIntervalSince1970 < [NSDate timeIntervalSinceReferenceDate] - ONE_WEEK) return;
        self.singleBlocks[block.blockPrev] = block;
//        // call get blocks, unless we already did with the previous block, or we're still downloading the chain
//        if (self.lastBlock.blockNo >= peer.versionLastBlock && ![self.lastOrphan.blockHash isEqual:block.blockPrev]) {
//            DDLogDebug(@"%@:%d calling getblocks", peer.host, peer.peerPort);
//            [peer sendGetBlocksMessageWithLocators:[self blockLocatorArray] andHashStop:nil];
//        }
        return;
    }

    block.blockNo = prev.blockNo + 1;
    NSTimeInterval transitionTime = [self transitionTimeForBlock:block inBatch:nil index:0];

    // verify block difficulty
    if (![block verifyDifficultyFromPreviousBlock:prev andTransitionTime:transitionTime]) {
        callback(block, NO);
        return;
    }

    // new block is on a fork
    if (block.blockNo <= BITCOIN_REFERENCE_BLOCK_HEIGHT) { // fork is older than the most recent checkpoint
        DDLogDebug(@"ignoring block on fork older than most recent checkpoint, fork height: %d, blockHash: %@",
                block.blockNo, block.blockHash);
        return;
    }

    // special case, if a new block is mined while we're rescaning the chain, mark as orphan til we're caught up
    if (block.blockNo <= self.lastBlock.blockNo) {
        [self addOrphan:block];
        return;
    }

    DDLogDebug(@"chain fork to height %d", block.blockNo);
    // if fork is shorter than main chain, ingore it for now
    if (block.blockNo > self.lastBlock.blockNo) {
        BTBlock *b = [self getSameParent:block with:self.lastBlock];
        DDLogDebug(@"reorganizing chain from height %d, new height is %d", b.blockNo, block.blockNo);
        [self rollbackBlock:b.blockNo];
    }
}

- (int)relayedBlockHeadersForMainChain:(NSArray *)blocks; {
    if (blocks.count == 0)
        return 0;
    NSMutableArray *blocksToAdd = [NSMutableArray new];
    NSUInteger knownCount = 0;
    BTBlock *prev = self.lastBlock;
    if (prev == nil)
        return 0;
    for (int i = 0; i < blocks.count; i++) {
        BTBlock *block = blocks[i];
        if (![block.blockPrev isEqualToData:prev.blockHash]) {
            BTBlock *alreadyIn = [self getBlock:block.blockHash];
            if (alreadyIn.isMain) {
                knownCount++;
                continue;
            }
            if (alreadyIn == nil) {
                continue;
            } else {
                self.singleBlocks[block.blockHash] = block;
                break;
            }
        }
        block.blockNo = prev.blockNo + 1;
        NSTimeInterval transitionTime = [self transitionTimeForBlock:block inBatch:blocksToAdd index:blocksToAdd.count];
        if (![block verifyDifficultyFromPreviousBlock:prev andTransitionTime:transitionTime]) {
            break;
        }

        block.isMain = YES;
        [blocksToAdd addObject:block];
        prev = block;
    }

    if (blocksToAdd.count > 0) {
        if (![self saveMainChainBlocks:blocksToAdd addingFromIndex:0]) return -1;
        _lastBlock = blocksToAdd[blocksToAdd.count - 1];
    }
    return (int)(knownCount + blocksToAdd.count);
}

- (int)relayedBlocks:(NSArray *)blocks; {
    int count = [self relayedBlocks:blocks registerMatches:nil];
    return MAX(0, count);
}

- (int)relayedBlocks:(NSArray *)blocks registerMatches:(BOOL (^)(BTBlock *block))registerMatches {
    BTBlock *tip = self.lastBlock;
    if (!tip || !blocks.count) return 0;
    BTBlock *prev = nil;
    NSUInteger knownCount = 0;
    for (NSUInteger i = 0; i < blocks.count; i++) {
        BTBlock *block = blocks[i];
        if (prev && ![block.blockPrev isEqual:prev.blockHash]) return 0;
        if (i == knownCount && ![block.blockPrev isEqual:tip.blockHash]) {
            BTBlock *known = [self getBlock:block.blockHash];
            if (!known.isMain || known.blockNo > tip.blockNo) return 0;
            block.blockNo = known.blockNo;
            knownCount++;
        } else {
            BTBlock *parent = prev ?: tip;
            block.blockNo = parent.blockNo + 1;
            NSTimeInterval time = [self transitionTimeForBlock:block inBatch:blocks index:i];
            if (![block verifyDifficultyFromPreviousBlock:parent andTransitionTime:time]) return 0;
        }
        block.isMain = YES;
        prev = block;
    }
    // Validate the whole batch before registering transactions or advancing the stored tip.
    for (BTBlock *block in blocks) {
        if (registerMatches && !registerMatches(block)) return -1;
    }
    if (![self saveMainChainBlocks:blocks addingFromIndex:knownCount]) return -1;
    if (knownCount < blocks.count) _lastBlock = blocks.lastObject;
    return (int)blocks.count;
}

- (BOOL)saveMainChainBlocks:(NSArray *)blocks addingFromIndex:(NSUInteger)index {
    BTBlockProvider *provider = [BTBlockProvider instance];
    BOOL saved = [provider saveMainChainBlocks:blocks addingFromIndex:index];
    // Opening a restored wallet must not prune its history before the tip is verified.
    if (saved && !self.cleanedOldBlocks) {
        [provider cleanOldBlock];
        self.cleanedOldBlocks = YES;
    }
    return saved;
}

- (NSArray *)blockLocatorArray {
    // append 10 most recent block hashes, descending, then continue appending, doubling the step back each time,
    // finishing with the genesis block (top, -1, -2, -3, -4, -5, -6, -7, -8, -9, -11, -15, -23, -39, -71, -135, ..., 0)
    NSMutableArray *locators = [NSMutableArray array];
    int32_t step = 1, start = 0;
    BTBlock *b = self.lastBlock;

    while (b && b.blockNo > 0) {
        [locators addObject:b.blockHash];
        if (++start >= 10) step *= 2;

        for (int32_t i = 0; b && i < step; i++) {
            b = [self getMainChainBlock:b.blockPrev];
        }
    }

    [locators addObject:GENESIS_BLOCK_HASH];

    return locators;
}

- (BOOL)rollbackForkFrom:(BTBlock *)tip to:(BTBlock *)ancestor {
    if (!tip || !ancestor || ![self.lastBlock.blockHash isEqual:tip.blockHash] ||
        tip.blockNo <= ancestor.blockNo || tip.blockNo - ancestor.blockNo >= BLOCK_DIFFICULTY_INTERVAL) return NO;
    if (![[BTBlockProvider instance] rollbackForkFrom:tip to:ancestor]) return NO;
    _lastBlock = ancestor;
    self.lastOrphan = nil;
    [self.singleBlocks removeAllObjects];
    return YES;
}

- (BOOL)rollbackBlock:(uint32_t)blockNo; {
    if (blockNo > self.lastBlock.blockNo)
        return NO;
    int delta = self.lastBlock.blockNo - blockNo;
    if (delta >= BLOCK_DIFFICULTY_INTERVAL || delta >= [self getBlockCount])
        return NO;

    NSMutableArray *blocks = [[BTBlockProvider instance] getBlocksFrom:blockNo];
    DDLogWarn(@"roll back block from %d to %d", self.lastBlock.blockNo, blockNo);
    for (BTBlock *blockItem in blocks) {
        [[BTBlockProvider instance] removeBlock:blockItem.blockHash];
        if (blockItem.isMain) {
            [[BTTxProvider instance] unConfirmTxByBlockNo:blockItem.blockNo];
        }
    }
    _lastBlock = [[BTBlockProvider instance] getLastBlock];
    if (_lastBlock) {
        DDLogWarn(@"there is no main block in sqlite!!");
    }
    return YES;
}

- (NSArray *)getAllBlocks {
    return [[BTBlockProvider instance] getAllBlocks];
}

- (NSArray *)getBlocksWithLimit:(NSInteger)limit {
    return [[BTBlockProvider instance] getBlocksWithLimit:limit];
}

@end
