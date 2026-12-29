//
//  BTBlock.m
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

#import "BTBlock.h"
#import "BTBlockChain.h"
#import "NSMutableData+Bitcoin.h"
#import "NSData+Bitcoin.h"
#import "NSData+Hash.h"
#import <openssl/bn.h>
#import "BTSettings.h"
#import "NSString+Base58.h"

//#define MAX_TIME_DRIFT    (2*60*60)     // the furthest in the future a block is allowed to be timestamped
//#define MAX_PROOF_OF_WORK 0x1d00ffffu   // highest value for difficulty target (higher values are less difficult)
//#define TARGET_TIMESPAN   (14*24*60*60) // the targeted timespan between difficulty target adjustments

// convert difficulty target format to bignum, as per: https://github.com/bitcoin/bitcoin/blob/master/src/uint256.h#L506
static BOOL setCompact(BIGNUM *bn, uint32_t compact) {
    uint32_t size = compact >> 24, word = compact & 0x007fffff;

    if (size > 3) {
        if (!BN_set_word(bn, word) || !BN_lshift(bn, bn, (size - 3) * 8)) return NO;
    }
    else if (!BN_set_word(bn, word >> (3 - size) * 8)) return NO;

    BN_set_negative(bn, (compact & 0x00800000) != 0);
    return YES;
}

static uint32_t getCompact(const BIGNUM *bn) {
    uint32_t size = (uint32_t) BN_num_bytes(bn), compact = 0;
    BIGNUM x;

    if (size > 3) {
        BN_init(&x);
        BOOL ok = BN_rshift(&x, bn, (size - 3) * 8);
        compact = ok ? BN_get_word(&x) : 0;
        BN_free(&x);
        if (!ok) return 0;
    }
    else compact = BN_get_word(bn) << (3 - size) * 8;

    if (compact & 0x00800000) { // if sign is already set, divide the mantissa by 256 and increment the exponent
        compact >>= 8;
        size++;
    }

    return (compact | size << 24) | (BN_is_negative(bn) ? 0x00800000 : 0);
}

// from https://en.bitcoin.it/wiki/Protocol_specification#Merkle_Trees
// Merkle trees are binary trees of hashes. Merkle trees in bitcoin use a double SHA-256, the SHA-256 hash of the
// SHA-256 hash of something. If, when forming a row in the tree (other than the root of the tree), it would have an odd
// number of elements, the final double-hash is duplicated to ensure that the row has an even number of hashes. First
// form the bottom row of the tree with the ordered double-SHA-256 hashes of the byte streams of the transactions in the
// block. Then the row above it consists of half that number of hashes. Each entry is the double-SHA-256 of the 64-byte
// concatenation of the corresponding two hashes below it in the tree. This procedure repeats recursively until we reach
// a row consisting of just a single double-hash. This is the merkle root of the tree.
//
// from https://github.com/bitcoin/bips/blob/master/bip-0037.mediawiki#Partial_Merkle_branch_format
// The encoding works as follows: we traverse the tree in depth-first order, storing a bit for each traversed node,
// signifying whether the node is the parent of at least one matched leaf txid (or a matched txid itself). In case we
// are at the leaf level, or this bit is 0, its merkle node hash is stored, and its children are not explored further.
// Otherwise, no hash is stored, but we recurse into both (or the only) child branch. During decoding, the same
// depth-first traversal is performed, consuming bits and hashes as they written during encoding.
//
// example tree with three transactions, where only tx2 is matched by the bloom filter:
//
//     merkleRoot
//      /     \
//    m1       m2
//   /  \     /  \
// tx1  tx2 tx3  tx3
//
// flag bits (little endian): 00001011 [merkleRoot = 1, m1 = 1, tx1 = 0, tx2 = 1, m2 = 0, byte padding = 000]
// hashes: [tx1, tx2, m2]

@implementation BTBlock {
    uint32_t _verifiedHistoricalHeight;
    BTBlock *_historyCheckpoint;
}

// message can be either a merkleblock or header message
+ (instancetype)blockWithMessage:(NSData *)message {
    return [[self alloc] initWithMessage:message];
}

- (instancetype)initWithMessage:(NSData *)message {
    if (!(self = [self init])) return nil;

    if (message.length < 80) return nil;

    NSUInteger off = 0, l = 0;

    _blockHash = [message subdataWithRange:NSMakeRange(0, 80)].SHA256_2;
    _blockVer = [message UInt32AtOffset:off];
    off += sizeof(uint32_t);
    _blockPrev = [message hashAtOffset:off];
    off += CC_SHA256_DIGEST_LENGTH;
    _blockRoot = [message hashAtOffset:off];
    off += CC_SHA256_DIGEST_LENGTH;
    _blockTime = [message UInt32AtOffset:off];
    off += sizeof(uint32_t);
    _blockBits = [message UInt32AtOffset:off];
    off += sizeof(uint32_t);
    _blockNonce = [message UInt32AtOffset:off];
    off += sizeof(uint32_t);
    _blockNo = BLOCK_UNKNOWN_HEIGHT;

    // Stored headers are 80 bytes. A headers reply appends a zero transaction count.
    if (message.length == off || (message.length == off + 1 && [message UInt8AtOffset:off] == 0)) return self;
    _totalTransactions = [message UInt32AtOffset:off];
    // For a header, toData appends a zero transaction count and two empty fields.
    if (!_totalTransactions && message.length == off + 6 && [message UInt16AtOffset:off + 4] == 0) return self;
    // Even a transaction with one input, one output and empty scripts needs 60 base bytes.
    if (!_totalTransactions || _totalTransactions > BT_MAX_BLOCK_BASE_SIZE / 60) return nil;
    off += sizeof(uint32_t);
    uint64_t count = [message varIntAtOffset:off length:&l];
    off += l;
    if (!count || count > _totalTransactions || off > message.length ||
        count > (message.length - off) / CC_SHA256_DIGEST_LENGTH) return nil;
    NSUInteger len = (NSUInteger)count * CC_SHA256_DIGEST_LENGTH;
    _hashes = [message subdataWithRange:NSMakeRange(off, len)];
    off += len;
    _flags = [message dataAtOffset:off length:&l];
    if (!_flags.length) return nil;

    return self;
}

- (instancetype)initWithBlockHash:(NSData *)blockHash version:(uint32_t)version prevBlock:(NSData *)prevBlock
                       merkleRoot:(NSData *)merkleRoot timestamp:(NSTimeInterval)timestamp target:(uint32_t)target nonce:(uint32_t)nonce
                totalTransactions:(uint32_t)totalTransactions hashes:(NSData *)hashes flags:(NSData *)flags height:(uint32_t)height {
    if (!(self = [self init])) return nil;

    _blockHash = blockHash;
    _blockVer = version;
    _blockPrev = prevBlock;
    _blockRoot = merkleRoot;
    _blockTime = (uint32_t) timestamp;
    _blockBits = target;
    _blockNonce = nonce;
    _totalTransactions = totalTransactions;
    _hashes = hashes;
    _flags = flags;
    _blockNo = height;

    return self;
}

// true if merkle tree and timestamp are valid, and proof-of-work matches the stated difficulty target
// NOTE: this only checks if the block difficulty matches the difficulty target in the header, it does not check if the
// target is correct for the block's height in the chain, use verifyDifficultyFromPreviousBlock: for that
- (BOOL)isValid {
    NSMutableData *d = [NSMutableData data];
    BIGNUM target, maxTarget;
    int hashIdx = 0, flagIdx = 0;
    NSData *merkleRoot =
            [self _walk:&hashIdx :&flagIdx :0 :^id(NSData *hash, BOOL flag) {
                return hash;
            } :^id(id left, id right) {
                if (!left) return nil;
                [d setData:left];
                [d appendData:right ?: left]; // if right branch is missing, duplicate left branch
                return d.SHA256_2;
            }];

    if (_totalTransactions > 0 && ![merkleRoot isEqual:_blockRoot]) return NO; // merkle root check failed

    //TODO: use estimated network time instead of system time (avoids timejacking attacks and misconfigured time)
    if (_blockTime - NSTimeIntervalSince1970 > [NSDate timeIntervalSinceReferenceDate] + MAX_TIME_DRIFT) return NO; // timestamp too far in future

    // check proof-of-work
    BN_init(&target);
    BN_init(&maxTarget);
    BOOL validTarget = setCompact(&target, _blockBits) && setCompact(&maxTarget, MAX_PROOF_OF_WORK) &&
            BN_cmp(&target, BN_value_one()) >= 0 && BN_cmp(&target, &maxTarget) <= 0;

    BIGNUM hash;
    BN_init(&hash);
    BOOL valid = validTarget && _blockHash.length == 32 && BN_bin2bn(_blockHash.reverse.bytes, 32, &hash) &&
            BN_cmp(&hash, &target) <= 0;
    BN_free(&target);
    BN_free(&maxTarget);
    BN_free(&hash);
    return valid;

}

- (NSData *)toData {
    NSMutableData *d = [NSMutableData data];

    [d appendUInt32:_blockVer];
    [d appendData:_blockPrev];
    [d appendData:_blockRoot];
    [d appendUInt32:_blockTime];
    [d appendUInt32:_blockBits];
    [d appendUInt32:_blockNonce];
    [d appendUInt32:_totalTransactions];
    [d appendVarInt:_hashes.length / CC_SHA256_DIGEST_LENGTH];
    [d appendData:_hashes];
    [d appendVarInt:_flags.length];
    [d appendData:_flags];

    return d;
}

// true if the given tx hash is included in the block
- (BOOL)containsTxHash:(NSData *)txHash {
    for (NSUInteger i = 0; i < _hashes.length / CC_SHA256_DIGEST_LENGTH; i += CC_SHA256_DIGEST_LENGTH) {
        if (![txHash isEqual:[_hashes hashAtOffset:i]]) continue;
        return YES;
    }

    return NO;
}

// returns an array of the matched tx hashes
- (NSArray *)txHashes {
    int hashIdx = 0, flagIdx = 0;
    NSArray *txHashes =
            [self _walk:&hashIdx :&flagIdx :0 :^id(NSData *hash, BOOL flag) {
                return (flag && hash) ? @[hash] : @[];
            } :^id(id left, id right) {
                return [left arrayByAddingObjectsFromArray:right];
            }];

    return txHashes;
}

// Verifies the block difficulty target is correct for the block's position in the chain. Transition time may be 0 if
// height is not a multiple of BLOCK_DIFFICULTY_INTERVAL.
//
- (NSData *)chainWorkAfter:(NSData *)previousWork {
    // floor(2^256 / (target + 1)), in unsigned big-endian order for comparisons.
    BN_CTX *ctx = BN_CTX_new();
    if (!ctx) return nil;
    BN_CTX_start(ctx);
    BIGNUM *target = BN_CTX_get(ctx), *numerator = BN_CTX_get(ctx), *work = BN_CTX_get(ctx);
    NSMutableData *result = nil;
    if (work && setCompact(target, self.blockBits) && BN_cmp(target, BN_value_one()) >= 0 &&
        BN_add_word(target, 1) && BN_set_bit(numerator, 256) && BN_div(work, NULL, numerator, target, ctx) &&
        (previousWork.length == 0 || (previousWork.length == 32 &&
         BN_bin2bn(previousWork.bytes, 32, numerator) && BN_add(work, work, numerator)))) {
        int length = BN_num_bytes(work);
        if (length > 0 && length <= 32) {
            result = [NSMutableData dataWithLength:32];
            BN_bn2bin(work, (uint8_t *)result.mutableBytes + 32 - length);
        }
    }
    BN_CTX_end(ctx);
    BN_CTX_free(ctx);
    return result;
}

- (BOOL)matchesHistoricalHash:(NSData *)hash atHeight:(uint32_t)height {
    if (![hash isEqual:_blockHash]) return NO;
    if (height && height % BLOCK_DIFFICULTY_INTERVAL == 0) {
        _verifiedHistoricalHeight = height;
        _historyCheckpoint = BTBlockChain.instance.spvCheckpoint;
    }
    return YES;
}

// The difficulty target algorithm works as follows:
// The target must be the same as in the previous block unless the block's height is a multiple of 2016. Every 2016
// blocks there is a difficulty transition where a new difficulty is calculated. The new target is the previous target
// multiplied by the time between the last transition block's timestamp and this one (in seconds), divided by the
// targeted time between transitions (14*24*60*60 seconds). If the new difficulty is more than 4x or less than 1/4 of
// the previous difficulty, the change is limited to either 4x or 1/4. There is also a minimum difficulty value
// intuitively named MAX_PROOF_OF_WORK... since larger values are less difficult.
- (BOOL)verifyDifficultyFromPreviousBlock:(BTBlock *)previous andTransitionTime:(NSTimeInterval)time {
    if (![_blockPrev isEqual:previous.blockHash] || _blockNo != previous.blockNo + 1) return NO;
    if ((_blockNo % BLOCK_DIFFICULTY_INTERVAL) == 0 && time == 0) {
#if BITCOIN_TESTNET
        return NO;
#else
        // A partial backup may lack the start of the first period it replays.
        BTBlock *checkpoint = BTBlockChain.instance.spvCheckpoint;
        if (_blockNo < checkpoint.blockNo && _verifiedHistoricalHeight == _blockNo && _historyCheckpoint == checkpoint)
            return _blockRoot.length == 32 && [self.toDataWithHash.SHA256_2 isEqual:_blockHash] && self.valid;
        return checkpoint && _blockNo == checkpoint.blockNo && [_blockPrev isEqual:checkpoint.blockPrev] &&
                _blockRoot.length == 32 && [_blockHash isEqual:checkpoint.blockHash] &&
                [self.toDataWithHash.SHA256_2 isEqual:_blockHash];
#endif
    }

#if BITCOIN_TESTNET
    //TODO: implement testnet difficulty rule check
    return YES; // don't worry about difficulty on testnet for now
#endif

    if ((_blockNo % BLOCK_DIFFICULTY_INTERVAL) != 0) return _blockBits == previous.blockBits;

    int32_t timespan = (int32_t) ((int64_t) previous.blockTime - (int64_t) time);
    BIGNUM target, maxTarget, span, targetSpan, bn;
    BN_CTX *ctx = BN_CTX_new();
    if (!ctx) return NO;

    // limit difficulty transition to -75% or +400%
    if (timespan < TARGET_TIMESPAN / 4) timespan = TARGET_TIMESPAN / 4;
    if (timespan > TARGET_TIMESPAN * 4) timespan = TARGET_TIMESPAN * 4;

    BN_CTX_start(ctx);
    BN_init(&target);
    BN_init(&maxTarget);
    BN_init(&span);
    BN_init(&targetSpan);
    BN_init(&bn);
    BOOL valid = setCompact(&target, previous.blockBits) && setCompact(&maxTarget, MAX_PROOF_OF_WORK) &&
            BN_set_word(&span, (unsigned int) timespan) && BN_set_word(&targetSpan, TARGET_TIMESPAN) &&
            BN_mul(&bn, &target, &span, ctx) && BN_div(&target, NULL, &bn, &targetSpan, ctx);
    const BIGNUM *limited = BN_cmp(&target, &maxTarget) > 0 ? &maxTarget : &target;
    valid = valid && _blockBits != 0 && _blockBits == getCompact(limited);
    BN_CTX_end(ctx);
    BN_CTX_free(ctx);

    BN_free(&target);
    BN_free(&maxTarget);
    BN_free(&span);
    BN_free(&targetSpan);
    BN_free(&bn);
    return valid;
}

// recursively walks the merkle tree in depth first order, calling leaf(hash, flag) for each stored hash, and
// branch(left, right) with the result from each branch
- (id)_walk:(int *)hashIdx :(int *)flagIdx :(int)depth :(id (^)(NSData *, BOOL))leaf :(id (^)(id, id))branch {
    if (!_totalTransactions || (*flagIdx) / 8 >= _flags.length ||
        *hashIdx >= _hashes.length / CC_SHA256_DIGEST_LENGTH) return leaf(nil, NO);

    BOOL flag = (BOOL) (((const uint8_t *) _flags.bytes)[*flagIdx / 8] & (1 << (*flagIdx % 8)));

    (*flagIdx)++;

    if (!flag || depth >= ceil(log2(_totalTransactions))) {
        NSData *hash = [_hashes hashAtOffset:(NSUInteger) ((*hashIdx) * CC_SHA256_DIGEST_LENGTH)];

        (*hashIdx)++;
        return leaf(hash, flag);
    }

    id left = [self _walk:hashIdx :flagIdx :depth + 1 :leaf :branch];
    id right = [self _walk:hashIdx :flagIdx :depth + 1 :leaf :branch];

    return branch(left, right);
}

- (NSUInteger)hash {
    if (_blockHash.length < sizeof(NSUInteger)) return [super hash];
    return *(const NSUInteger *) _blockHash.bytes;
}

- (BOOL)isEqual:(id)object {
    if (object == self) {
        return YES;
    }
    if (![object isKindOfClass:[BTBlock class]]) {
        return NO;
    }
    BTBlock *item = (BTBlock *) object;
    return (self.blockNo == item.blockNo) && [self.blockHash isEqualToData:item.blockHash]
            && (self.blockVer == item.blockVer) && (self.blockBits == item.blockBits)
            && (self.blockNonce == item.blockNonce) && (self.blockTime == item.blockTime)
            && self.isMain == item.isMain;
}

- (NSData *)toDataWithHash {
    int size = (int) self.blockPrev.length + (int) self.blockRoot.length + 64 * 4 + 4;
    NSMutableData *d = [NSMutableData dataWithCapacity:(NSUInteger) size];
    [d appendUInt32:self.blockVer];
    [d appendData:self.blockPrev];
    [d appendData:self.blockRoot];
    [d appendUInt32:self.blockTime];
    [d appendUInt32:self.blockBits];
    [d appendUInt32:self.blockNonce];
    return d;
}

//- (BTBlockItem *)formatToBlockItem; {
//    BTBlockItem *blockItem = [BTBlockItem new];
//    blockItem.blockHash = self.blockHash;
//    blockItem.blockVer = self.blockVer;
//    blockItem.blockPrev = self.blockPrev;
//    blockItem.blockRoot = self.blockRoot;
//    blockItem.blockTime = self.blockTime;
//    blockItem.blockBits = self.blockBits;
//    blockItem.blockNonce = self.blockNonce;
//    blockItem.blockNo = self.blockNo;
//    blockItem.isMain = self.isMain;
//    return blockItem;
//}

//+ (instancetype)blockWithBlockItem:(BTBlockItem *)blockItem;{
//    return [[self alloc] initWithBlockItem:blockItem];
//}

//- (instancetype)initWithBlockItem:(BTBlockItem *) blockItem;{
//    if (! (self = [self init])) return nil;
//
//    _blockHash = blockItem.blockHash;
//    _blockVer = blockItem.blockVer;
//    _blockPrev = blockItem.blockPrev;
//    _blockRoot = blockItem.blockRoot;
//    _blockTime = blockItem.blockTime;
//    _blockBits = blockItem.blockBits;
//    _blockNonce = blockItem.blockNonce;
//    _blockNo = blockItem.blockNo;
//    _isMain = blockItem.isMain;
//
//    return self;
//}

- initWithBlockNo:(uint32_t)blockNo blockHash:(NSData *)blockHash blockRoot:(NSData *)blockRoot blockVer:(uint32_t)blockVer
        blockBits:(uint32_t)blockBits blockNonce:(uint32_t)blockNonce blockTime:(uint32_t)blockTime
        blockPrev:(NSData *)blockPrev isMain:(BOOL)isMain; {
    if (!(self = [self init])) return nil;

    _blockNo = blockNo;
    _blockHash = blockHash;
    _blockRoot = blockRoot;
    _blockVer = blockVer;
    _blockTime = blockTime;
    _blockBits = blockBits;
    _blockNonce = blockNonce;
    _blockPrev = blockPrev;
    _isMain = isMain;

    return self;
}

- (instancetype)initWithVersion:(uint32_t)version prevBlock:(NSData *)prevBlock merkleRoot:(NSData *)merkleRoot timestamp:(NSTimeInterval)timestamp target:(uint32_t)target nonce:(uint32_t)nonce height:(uint32_t)height {
    if (!(self = [self init])) {
        return nil;
    }
    _blockVer = version;
    _blockPrev = prevBlock;
    _blockRoot = merkleRoot;
    _blockTime = (uint32_t) timestamp;
    _blockBits = target;
    _blockNonce = nonce;
    _blockNo = height;
    _blockHash = [[self toDataWithHash] SHA256_2];

    return self;
}
@end
