//
//  BTBlockChain.h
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

#import <Foundation/Foundation.h>
#import "BTBlock.h"
#import "NSString+Base58.h"
#import "NSData+Hash.h"
#import "BTPeer.h"

@interface BTBlockChain : NSObject

@property(nonatomic, strong) NSMutableDictionary *singleBlocks;
@property(nonatomic, strong, readonly) BTBlock *lastBlock;
@property(atomic, strong, readonly) BTBlock *spvCheckpoint;
// The existing wallet tip itself was verified at the checkpoint height.
@property(atomic, readonly) BOOL restoredAtCheckpoint;


+ (instancetype)instance;

// Apply an already loaded SQLite snapshot only if the startup tip is still missing.
- (BOOL)restoreMissingTipFromChain:(BTBlockChain *)stored;

+ (BOOL)isValidSPVBlock:(BTBlock *)block;
- (BOOL)addSPVBlock:(BTBlock *)block;
// Set a starting point for an existing wallet without moving or replacing its SQLite tip.
- (BOOL)useSPVCheckpoint:(BTBlock *)block;
// For a missing boundary or a tip at the boundary, after a peer proves the exact tip.
// The caller checks local history before applying this proof. No SQLite reads here.
- (BOOL)useSPVCheckpoint:(BTBlock *)block forVerifiedTip:(BTBlock *)tip;
- (BOOL)correctInitialBlock:(BTBlock *)confirmed;

- (BTBlock *)getBlock:(NSData *)blockHash;

- (int)getBlockCount;

- (NSArray *)blockLocatorArray;

- (void)relayedBlock:(BTBlock *)block withCallback:(void (^)(BTBlock *b, BOOL isConfirm))callback;

// A positive result counts accepted blocks, zero is invalid data, and -1 is a local write failure.
- (void)relayedBlock:(BTBlock *)block registerMatches:(BOOL (^)(BTBlock *block))registerMatches
          withResult:(void (^)(BTBlock *block, NSInteger result))callback;

- (int)relayedBlockHeadersForMainChain:(NSArray *)blocks;

- (int)relayedBlocks:(NSArray *)blocks;
- (int)relayedBlocks:(NSArray *)blocks registerMatches:(BOOL (^)(BTBlock *block))registerMatches;

- (BOOL)rollbackForkFrom:(BTBlock *)tip to:(BTBlock *)ancestor;

- (BOOL)rollbackBlock:(uint32_t)blockNo;

- (NSArray *)getAllBlocks;

- (NSArray *)getBlocksWithLimit:(NSInteger)limit;

@end
