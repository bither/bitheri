//
//  BTBlockProvider.m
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

#import "BTBlockProvider.h"
#import "BTTxProvider.h"
#import "BTDatabaseManager.h"
#import "NSString+Base58.h"
#import "BTSettings.h"

@implementation BTBlockProvider {

}

+ (instancetype)instance; {
    static BTBlockProvider *blockProvider = nil;
    static dispatch_once_t once;

    dispatch_once(&once, ^{
        blockProvider = [[BTBlockProvider alloc] init];
    });
    return blockProvider;
}

- (NSMutableArray *)getAllBlocks; {
    __block NSMutableArray *blocks = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select * from blocks order by block_no desc";
        FMResultSet *rs = [db executeQuery:sql];
        while ([rs next]) {
            [blocks addObject:[self format:rs]];
        }
        [rs close];
    }];
    return blocks;
}

- (NSArray *)getBlocksWithLimit:(NSInteger)limit {
    __block NSMutableArray *blocks = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = [NSString stringWithFormat:@"select * from blocks where is_main=? order by block_no desc limit %ld", (long) limit];
        FMResultSet *rs = [db executeQuery:sql, @1];
        while ([rs next]) {
            [blocks addObject:[self format:rs]];
        }
        [rs close];
    }];
    return blocks;
}

- (NSMutableArray *)getBlocksFrom:(uint)blockNo; {
    __block NSMutableArray *blocks = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select * from blocks where block_no>? order by block_no desc";
        FMResultSet *rs = [db executeQuery:sql, @(blockNo)];
        while ([rs next]) {
            [blocks addObject:[self format:rs]];
        }
        [rs close];
    }];
    return blocks;
}

- (int)getBlockCount {
    __block int count = 0;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select count(*) cnt from blocks ";
        FMResultSet *rs = [db executeQuery:sql];
        if ([rs next]) {
            count = [rs intForColumn:@"cnt"];
        }
        [rs close];
    }];
    return count;
}

- (BTBlock *)getLastBlock {
    __block BTBlock *blockItem = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select * from blocks where is_main=? order by block_no desc limit 1";
        FMResultSet *rs = [db executeQuery:sql, @1];
        while ([rs next]) {
            blockItem = [self format:rs];
        }
        [rs close];
    }];
    return blockItem;
}

// Older wallets retain the current difficulty boundary and usually the preceding one.
- (BTBlock *)getSPVBlockForHeight:(uint32_t)height {
    return [self getSPVBlockForHeight:height readFailed:NULL];
}

- (BTBlock *)getSPVBlockForHeight:(uint32_t)height readFailed:(BOOL *)readFailed {
    if (readFailed) *readFailed = NO;
    uint32_t start = height - height % BLOCK_DIFFICULTY_INTERVAL;
    if (start < BLOCK_DIFFICULTY_INTERVAL) return nil;
    __block BTBlock *block = nil;
    __block BOOL failed = YES;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        FMResultSet *rs = [db executeQuery:@"select * from blocks where is_main=1 and block_no in (?,?) and block_no>0 "
                           "order by block_no asc limit 1", @(start - BLOCK_DIFFICULTY_INTERVAL), @(start)];
        if (!rs) return;
        NSError *error = nil;
        if ([rs nextWithError:&error]) block = [self format:rs];
        failed = error != nil;
        [rs close];
    }];
    if (readFailed) *readFailed = failed;
    return block;
}

- (BTBlock *)getLastOrphanBlock {
    __block BTBlock *blockItem = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select * from blocks where is_main=? order by block_no desc limit 1";
        FMResultSet *rs = [db executeQuery:sql, @0];
        while ([rs next]) {
            blockItem = [self format:rs];
        }
        [rs close];
    }];
    return blockItem;
}

- (BTBlock *)getBlock:(NSData *)blockHash {
    __block BTBlock *blockItem = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select * from blocks where block_hash=? ";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:blockHash]];
        if ([rs next]) {
            blockItem = [self format:rs];
        }
        [rs close];
    }];
    return blockItem;
}

- (BTBlock *)getOrphanBlockByPrevHash:(NSData *)prevHash; {
    __block BTBlock *blockItem = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select * from blocks where block_prev=? and is_main=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:prevHash], @(NO)];
        if ([rs next]) {
            blockItem = [self format:rs];
        }
        [rs close];
    }];
    return blockItem;
}

- (BTBlock *)getMainChainBlock:(NSData *)blockHash; {
    __block BTBlock *blockItem = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select * from blocks where block_hash=? and is_main=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:blockHash], @(YES)];
        if ([rs next]) {
            blockItem = [self format:rs];
        }
        [rs close];
    }];
    return blockItem;
}

- (NSArray *)exists:(NSSet *)blockHashes; {
    __block NSMutableArray *exists = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select count(0) cnt from blocks where block_hash=?";
        for (NSData *blockHash in blockHashes) {
            FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:blockHash]];
            while ([rs next]) {
                int cnt = [rs intForColumn:@"cnt"];
                if (cnt == 1) {
                    [exists addObject:blockHash];
                }
            }
            [rs close];
        }
    }];
    return exists;
}

- (BOOL)isExist:(NSData *)blockHash; {
    __block BOOL result = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select count(0) cnt from blocks where block_hash=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:blockHash]];
        while ([rs next]) {
            int cnt = [rs intForColumn:@"cnt"];
            if (cnt > 0) {
                result = YES;
            }
        }
        [rs close];
    }];
    return result;
}

- (BOOL)blockExists:(NSData *)blockHash db:(FMDatabase *)db {
    NSString *sql = @"select count(0) cnt from blocks where block_hash=?";
    FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:blockHash]];
    int cnt = 0;
    if ([rs next]) {
        cnt = [rs intForColumn:@"cnt"];
    }
    [rs close];
    return cnt == 1;
}

- (void)addBlock:(BTBlock *)block {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        if (![self blockExists:block.blockHash db:db]) {
            [self addBlock:block db:db onlyIfEmpty:NO];
        }
    }];
}

- (void)addBlocks:(NSArray *)blocks; {
    NSMutableArray *addBlocks = [NSMutableArray array];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        for (BTBlock *blockItem in blocks) {
            if (![self blockExists:blockItem.blockHash db:db]) {
                [addBlocks addObject:blockItem];
            }
        }
        [db beginTransaction];
        for (BTBlock *block in addBlocks) {
            [self addBlock:block db:db onlyIfEmpty:NO];
        }
        [db commit];
    }];
}

- (void)updateBlock:(NSData *)blockHash withIsMain:(BOOL)isMain; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"update blocks set is_main=? where block_hash=?";
        [db executeUpdate:sql, @(isMain), [NSString base58WithData:blockHash]];
    }];
}

- (BOOL)insertInitialBlock:(BTBlock *)block {
    __block BOOL saved = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        saved = [self addBlock:block db:db onlyIfEmpty:YES];
    }];
    return saved;
}

- (BOOL)replaceInitialBlock:(BTBlock *)seed withBlock:(BTBlock *)block {
    __block BOOL saved = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        saved = [db executeUpdate:@"update blocks set block_no=?,block_hash=?,block_root=?,block_ver=?,"
                "block_bits=?,block_nonce=?,block_time=?,block_prev=? where is_main=1 and block_no=? "
                "and block_hash=? and (select count(*) from blocks)=1 "
                "and not exists (select 1 from txs where block_no=?)",
                @(block.blockNo), [NSString base58WithData:block.blockHash], [NSString base58WithData:block.blockRoot],
                @(block.blockVer), @(block.blockBits), @(block.blockNonce), @(block.blockTime),
                [NSString base58WithData:block.blockPrev], @(seed.blockNo), [NSString base58WithData:seed.blockHash],
                @(seed.blockNo)]
                && db.changes == 1;
    }];
    return saved;
}

- (BOOL)addBlock:(BTBlock *)block db:(FMDatabase *)db onlyIfEmpty:(BOOL)onlyIfEmpty {
    NSString *sql = @"insert into blocks(block_no,block_hash,block_root,block_ver,block_bits,block_nonce,block_time"
            ",block_prev,is_main) select ?,?,?,?,?,?,?,?,?";
    if (onlyIfEmpty) sql = [sql stringByAppendingString:@" where not exists (select 1 from blocks)"];
    return [db executeUpdate:sql, @(block.blockNo), [NSString base58WithData:block.blockHash]
            , [NSString base58WithData:block.blockRoot], @(block.blockVer)
            , @(block.blockBits), @(block.blockNonce)
            , @(block.blockTime), [NSString base58WithData:block.blockPrev], @(block.isMain)] && db.changes == 1;
}

// New blocks and wallet confirmations share the transaction that advances the sync cursor.
- (BOOL)saveMainChainBlocks:(NSArray *)blocks addingFromIndex:(NSUInteger)index inDatabase:(FMDatabase *)db {
    if (![db beginTransaction]) return NO;
    for (NSUInteger i = 0; i < blocks.count; i++) {
        BTBlock *block = blocks[i];
        if (i >= index) {
            if ([self blockExists:block.blockHash db:db]) {
                if (![db executeUpdate:@"update blocks set is_main=1 where block_hash=? and block_no=?",
                        [NSString base58WithData:block.blockHash], @(block.blockNo)] || db.changes != 1) break;
            } else if (![self addBlock:block db:db onlyIfEmpty:NO]) break;
        }
        if (block.totalTransactions && ![[BTTxProvider instance] confirmTx:block.txHashes withBlockNo:block.blockNo inDatabase:db]) break;
        if (i + 1 == blocks.count && [db commit]) return YES;
    }
    [db rollback];
    return NO;
}

- (BOOL)saveMainChainBlocks:(NSArray *)blocks addingFromIndex:(NSUInteger)index {
    __block BOOL saved = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        saved = [self saveMainChainBlocks:blocks addingFromIndex:index inDatabase:db];
    }];
    return saved;
}

- (void)removeBlock:(NSData *)blockHash; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"delete from blocks where block_hash=?";
        [db executeUpdate:sql, [NSString base58WithData:blockHash]];
    }];
}

// The header suffix and its transaction confirmations must move together on a reorg.
- (BOOL)rollbackForkFrom:(BTBlock *)tip to:(BTBlock *)ancestor inDatabase:(FMDatabase *)db {
    if (![db beginTransaction]) return NO;
    FMResultSet *rs = [db executeQuery:@"select block_hash from blocks where is_main=1 order by block_no desc limit 1"];
    BOOL sameTip = [rs next] && [[rs stringForColumnIndex:0] isEqual:[NSString base58WithData:tip.blockHash]];
    [rs close];
    rs = [db executeQuery:@"select 1 from blocks where is_main=1 and block_no=? and block_hash=?",
          @(ancestor.blockNo), [NSString base58WithData:ancestor.blockHash]];
    BOOL sameAncestor = [rs next];
    [rs close];
    if (sameTip && sameAncestor && tip.blockNo > ancestor.blockNo &&
        [db executeUpdate:@"update txs set block_no=null where block_no in "
                           "(select block_no from blocks where is_main=1 and block_no>?)", @(ancestor.blockNo)] &&
        [db executeUpdate:@"delete from blocks where block_no>?", @(ancestor.blockNo)] && [db commit]) return YES;
    [db rollback];
    return NO;
}

- (BOOL)rollbackForkFrom:(BTBlock *)tip to:(BTBlock *)ancestor {
    __block BOOL success = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        success = [self rollbackForkFrom:tip to:ancestor inDatabase:db];
    }];
    return success;
}

- (void)cleanOldBlock; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select count(0) cnt from blocks";
        FMResultSet *rs = [db executeQuery:sql];
        int cnt = 0;
        if ([rs next]) {
            cnt = [rs intForColumn:@"cnt"];
        }
        [rs close];
        if (cnt > 5000) {
            sql = @"select max(block_no) max_block_no from blocks where is_main=1";
            rs = [db executeQuery:sql];
            int maxBlockNo = 0;
            if ([rs next]) {
                maxBlockNo = [rs intForColumn:@"max_block_no"];
            }
            [rs close];
            int blockNo = maxBlockNo - BLOCK_DIFFICULTY_INTERVAL - maxBlockNo % BLOCK_DIFFICULTY_INTERVAL;
            sql = @"delete from blocks where block_no<?";
            [db executeUpdate:sql, @(blockNo)];
        }
    }];
}

- (BTBlock *)format:(FMResultSet *)rs {
    uint32_t blockNo = (uint) [rs intForColumn:@"block_no"];
    NSData *blockHash = [[rs stringForColumn:@"block_hash"] base58ToData];
    NSData *blockRoot = [[rs stringForColumn:@"block_root"] base58ToData];
    uint32_t blockVer = (uint) [rs intForColumn:@"block_ver"];
    uint32_t blockBits = (uint) [rs intForColumn:@"block_bits"];
    uint32_t blockNonce = (uint) [rs intForColumn:@"block_nonce"];
    uint32_t blockTime = (uint) [rs intForColumn:@"block_time"];
    NSData *blockPrev = [[rs stringForColumn:@"block_prev"] base58ToData];
    BOOL isMain = [rs boolForColumn:@"is_main"];
    return [[BTBlock alloc] initWithBlockNo:blockNo blockHash:blockHash blockRoot:blockRoot blockVer:blockVer blockBits:blockBits
                                 blockNonce:blockNonce blockTime:blockTime blockPrev:blockPrev isMain:isMain];
}

@end