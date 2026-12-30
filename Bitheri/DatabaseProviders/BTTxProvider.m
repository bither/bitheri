//
//  BTTxProvider.m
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

#import "BTTxProvider.h"
#import "BTIn.h"
#import "BTTxHelper.h"
#import "BTHDAccountAddressProvider.h"
#import "BTAddressManager.h"

@implementation BTTxProvider {

}

+ (instancetype)instance; {
    static BTTxProvider *txProvider = nil;
    static dispatch_once_t one;

    dispatch_once(&one, ^{
        txProvider = [[BTTxProvider alloc] init];
    });
    return txProvider;
}

- (void)getTxByAddress:(NSString *)address callback:(ArrayResponseBlock)callback; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSMutableArray *txs = [NSMutableArray new];
        NSString *sql = @"select b.* from addresses_txs a, txs b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.block_no";
        FMResultSet *rs = [db executeQuery:sql, address];
        while ([rs next]) {
            [txs addObject:[BTTxHelper format:rs]];
        }
        [rs close];
        callback(txs);
    }];
}

- (NSArray *)getTxByAddress:(NSString *)address; {
    __block NSMutableArray *txs = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        txs = [NSMutableArray new];
        NSString *sql = @"select b.* from addresses_txs a, txs b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.block_no";
        FMResultSet *rs = [db executeQuery:sql, address];
        while ([rs next]) {
            [txs addObject:[BTTxHelper format:rs]];
        }
        [rs close];
    }];
    return txs;
}

- (void)getTxAndDetailByAddress:(NSString *)address callback:(ArrayResponseBlock)callback; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSMutableArray *txs = [NSMutableArray new];
        NSMutableDictionary *txDict = [NSMutableDictionary new];
        NSString *sql = @"select b.* from addresses_txs a, txs b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.block_no";
        FMResultSet *rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTTx *txItem = [BTTxHelper format:rs];
            txItem.ins = [NSMutableArray new];
            txItem.outs = [NSMutableArray new];
            [txs addObject:txItem];
            txDict[txItem.txHash] = txItem;
        }
        [rs close];

        sql = @"select b.* from addresses_txs a, ins b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.tx_hash ,b.in_sn";
        rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTIn *inItem = [BTTxHelper formatIn:rs];
            BTTx *txItem = txDict[inItem.txHash];
            [txItem.ins addObject:inItem];
            inItem.tx = txItem;
        }
        [rs close];

        sql = @"select b.* from addresses_txs a, outs b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.tx_hash,b.out_sn";
        rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTOut *outItem = [BTTxHelper formatOut:rs];
            BTTx *txItem = txDict[outItem.txHash];
            [txItem.outs addObject:outItem];
            outItem.tx = txItem;
        }
        [rs close];

        callback(txs);
    }];
}

- (NSArray *)getTxAndDetailByAddress:(NSString *)address; {
    __block NSMutableArray *txs = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        txs = [NSMutableArray new];
        NSMutableDictionary *txDict = [NSMutableDictionary new];
        NSString *sql = @"select b.* from addresses_txs a, txs b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.block_no";
        FMResultSet *rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTTx *txItem = [BTTxHelper format:rs];
            txItem.ins = [NSMutableArray new];
            txItem.outs = [NSMutableArray new];
            [txs addObject:txItem];
            txDict[txItem.txHash] = txItem;
        }
        [rs close];

        sql = @"select b.* from addresses_txs a, ins b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.tx_hash ,b.in_sn";
        rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTIn *inItem = [BTTxHelper formatIn:rs];
            BTTx *txItem = txDict[inItem.txHash];
            [txItem.ins addObject:inItem];
            inItem.tx = txItem;
        }
        [rs close];

        sql = @"select b.* from addresses_txs a, outs b where a.tx_hash=b.tx_hash and a.address=? "
                "order by b.tx_hash,b.out_sn";
        rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTOut *outItem = [BTTxHelper formatOut:rs];
            BTTx *txItem = txDict[outItem.txHash];
            [txItem.outs addObject:outItem];
            outItem.tx = txItem;
        }
        [rs close];
    }];
    return txs;
}


- (NSArray *)getTxAndDetailByAddress:(NSString *)address andPage:(int)page; {
    __block NSMutableArray *txs = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSMutableDictionary *txDict = [NSMutableDictionary new];
        int start = (page - 1) * TX_PAGE_SIZE;
        NSString *sql = @"select b.* from addresses_txs a, txs b"
                " where a.tx_hash=b.tx_hash and a.address=? order by ifnull(b.block_no,4294967295) desc limit ?,? ";
        FMResultSet *rs = [db executeQuery:sql, address, @(start), @(TX_PAGE_SIZE)];
        NSMutableString *txsStrBuilder = [NSMutableString new];
        while ([rs next]) {
            BTTx *txItem = [BTTxHelper format:rs];
            txItem.ins = [NSMutableArray new];
            txItem.outs = [NSMutableArray new];
            [txs addObject:txItem];
            txDict[txItem.txHash] = txItem;
            [txsStrBuilder appendFormat:@"'%@',", [NSString base58WithData:txItem.txHash]];
        }
        [rs close];

        if (txsStrBuilder.length > 1) {
            NSString *txsStr = [txsStrBuilder substringToIndex:txsStrBuilder.length - 1];
            sql = [NSString stringWithFormat:@"select b.* from ins b where b.tx_hash in (%@)"
                                                     " order by b.tx_hash ,b.in_sn", txsStr];
            rs = [db executeQuery:sql];
            while ([rs next]) {
                BTIn *inItem = [BTTxHelper formatIn:rs];
                BTTx *txItem = txDict[inItem.txHash];
                [txItem.ins addObject:inItem];
                inItem.tx = txItem;
            }
            [rs close];

            sql = [NSString stringWithFormat:@"select b.* from outs b where b.tx_hash in (%@)"
                                                     " order by b.tx_hash,b.out_sn", txsStr];
            rs = [db executeQuery:sql];
            while ([rs next]) {
                BTOut *outItem = [BTTxHelper formatOut:rs];
                BTTx *txItem = txDict[outItem.txHash];
                [txItem.outs addObject:outItem];
                outItem.tx = txItem;
            }
            [rs close];
        }
    }];
    return txs;
}


- (uint64_t)sentFromAddress:(NSData *)txHash address:(NSString *)address {

    __block uint64_t result = 0;

    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select  sum(o.out_value) out_value from ins i,outs o where "
                " i.tx_hash=? and o.tx_hash=i.prev_tx_hash and i.prev_out_sn=o.out_sn and o.out_address=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:txHash], address];

        if ([rs next]) {
            if ([rs columnIndexForName:@"out_value"] >= 0) {
                result = (uint64_t) [rs longLongIntForColumn:@"out_value"];
            }

        }
        [rs close];
    }];

    return result;
}

- (NSArray *)getPublishedTxs {
    __block NSMutableArray *txs = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        txs = [NSMutableArray new];
        NSMutableDictionary *txDict = [NSMutableDictionary new];
        NSString *sql = @"select a.* from txs a where a.block_no is null order by a.tx_hash";
        FMResultSet *rs = [db executeQuery:sql];
        while ([rs next]) {
            BTTx *txItem = [BTTxHelper format:rs];
            txItem.ins = [NSMutableArray new];
            txItem.outs = [NSMutableArray new];
            [txs addObject:txItem];
            txDict[txItem.txHash] = txItem;
        }
        [rs close];

        sql = @"select b.* from txs a, ins b where a.tx_hash=b.tx_hash and a.block_no is null order by b.tx_hash,b.in_sn";
        rs = [db executeQuery:sql];
        while ([rs next]) {
            BTIn *inItem = [BTTxHelper formatIn:rs];
            BTTx *txItem = txDict[inItem.txHash];
            [txItem.ins addObject:inItem];
            inItem.tx = txItem;
        }
        [rs close];

        sql = @"select b.* from txs a, outs b where a.tx_hash=b.tx_hash and a.block_no is null order by b.tx_hash,b.out_sn";
        rs = [db executeQuery:sql];
        while ([rs next]) {
            BTOut *outItem = [BTTxHelper formatOut:rs];
            BTTx *txItem = txDict[outItem.txHash];
            [txItem.outs addObject:outItem];
            outItem.tx = txItem;
        }
        [rs close];
    }];
    return txs;
}

- (BTTx *)getTxDetailByTxHash:(NSData *)txHash; {
    __block BTTx *txItem = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *txHashStr = [NSString base58WithData:txHash];
        NSString *sql = @"select * from txs where tx_hash=?";
        FMResultSet *rs = [db executeQuery:sql, txHashStr];
        if ([rs next]) {
            txItem = [BTTxHelper format:rs];
            [rs close];
        } else {
            [rs close];
            return;
        }
        txItem.ins = [NSMutableArray new];
        txItem.outs = [NSMutableArray new];
        sql = @"select * from ins where tx_hash=? order by in_sn";
        rs = [db executeQuery:sql, txHashStr];
        while ([rs next]) {
            BTIn *inItem = [BTTxHelper formatIn:rs];
            [txItem.ins addObject:inItem];
            inItem.tx = txItem;
        }
        [rs close];

        sql = @"select * from outs where tx_hash=? order by out_sn";
        rs = [db executeQuery:sql, txHashStr];
        while ([rs next]) {
            BTOut *outItem = [BTTxHelper formatOut:rs];
            [txItem.outs addObject:outItem];
            outItem.tx = txItem;
        }
        [rs close];
    }];
    return txItem;
}

- (BOOL)isExist:(NSData *)txHash; {
    __block BOOL result = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select count(0) from txs where tx_hash=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:txHash]];
        if ([rs next]) {
            result = [rs intForColumnIndex:0] > 0;
        }
        [rs close];
    }];
    return result;
}


- (void)add:(BTTx *)txItem {
    [self saveTransaction:txItem];
}

- (BOOL)saveTransaction:(BTTx *)txItem {
    return [self saveTransaction:txItem compressedAccountId:0 missingOutputs:nil];
}

- (BOOL)saveTransaction:(BTTx *)txItem compressedAccountId:(NSInteger)accountId missingOutputs:(NSIndexSet *)missingOutputs {
    __block BOOL saved = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        saved = [self saveTransaction:txItem inDatabase:db compressedAccountId:accountId missingOutputs:missingOutputs];
    }];
    return saved;
}

- (BOOL)saveTransaction:(BTTx *)txItem inDatabase:(FMDatabase *)db {
    return [self saveTransaction:txItem inDatabase:db compressedAccountId:0 missingOutputs:nil];
}

- (BOOL)saveTransaction:(BTTx *)txItem inDatabase:(FMDatabase *)db
    compressedAccountId:(NSInteger)accountId missingOutputs:(NSIndexSet *)missingOutputs {
    if (![db beginTransaction]) return NO;
    NSError *error = nil;
    NSNumber *blockNo = nil;
    if (txItem.blockNo != TX_UNCONFIRMED) {
        blockNo = @(txItem.blockNo);
    }
    NSString *sql = @"insert or ignore into txs(block_no, tx_hash, source, tx_ver, tx_locktime, tx_time) values(?,?,?,?,?,?)";
    BOOL success = [db executeUpdate:sql, blockNo, [NSString base58WithData:txItem.txHash]
            , @(txItem.source), @(txItem.txVer), @(txItem.txLockTime), @(txItem.txTime)];
    // query in's prev out, get addresses and txs.
    // update prev out\'s status to spend
    // todo: need consider the coin base's condition in later
    NSMutableArray *addressesTxsRels = [NSMutableArray new];
    for (BTIn *inItem in txItem.ins) {
        sql = @"select out_address from outs where tx_hash=? and out_sn=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:inItem.prevTxHash]
                , @(inItem.prevOutSn)];
        success = success && rs != nil;
        while ([rs nextWithError:&error]) {
            if (![rs columnIsNull:@"out_address"]) {
                [addressesTxsRels addObject:@[[rs stringForColumn:@"out_address"], txItem.txHash]];
            }
        }
        [rs close];
        sql = @"insert or ignore into ins(tx_hash,in_sn,prev_tx_hash,prev_out_sn,in_signature,in_sequence) values(?,?,?,?,?,?)";
        NSString *inSignature = nil;
        if (inItem.inSignature != (id) [NSNull null]) {
            inSignature = [NSString base58WithData:inItem.inSignature];
        }
        success = success && [db executeUpdate:sql, [NSString base58WithData:inItem.txHash]
                , @(inItem.inSn), [NSString base58WithData:inItem.prevTxHash]
                , @(inItem.prevOutSn), inSignature, @(inItem.inSequence)];
        sql = @"update outs set out_status=? where tx_hash=? and out_sn=?";
        success = success && [db executeUpdate:sql, @(spent)
                , [NSString base58WithData:inItem.prevTxHash], @(inItem.prevOutSn)];
    }

    // insert outs and get the out\'s addresses
    NSString *backfillOut = nil;
    if (accountId > 0) {
        // A peer replay carries no spend history. Match the original output number even after compression.
        backfillOut = [NSString stringWithFormat:
                @"insert or replace into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                 "values(?,?,?,?,coalesce((select out_status from outs where tx_hash=?1 and out_sn=?2 "
                 "and out_status in (%d,%d)),?),?,?)", spent, reloadSpent];
    }
    for (BTOut *outItem in txItem.outs) {
        sql = backfillOut && outItem.outStatus == unspent ? backfillOut :
                @"insert or replace into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) values(?,?,?,?,?,?,?)";
        NSNumber *hdAccountId = nil;
        if (outItem.hdAccountId > -1) {
            hdAccountId = @(outItem.hdAccountId);
        }
        success = success && [db executeUpdate:sql, [NSString base58WithData:outItem.txHash]
                , @(outItem.outSn), [NSString base58WithData:outItem.outScript]
                , @(outItem.outValue), @(outItem.outStatus)
                , outItem.outAddress, hdAccountId];
        if (outItem.outAddress != nil) {
            [addressesTxsRels addObject:@[outItem.outAddress, txItem.txHash]];
        }

        // A replay for another address must not issue HD addresses for outputs already in history.
        BOOL alreadyStored = accountId > 0 && outItem.hdAccountId == accountId && ![missingOutputs containsIndex:outItem.outSn];
        if (outItem.hdAccountId > -1 && !alreadyStored) {
            // update hd account address 's issued
            FMResultSet *rs = [db executeQuery:@"select hd_account_id,path_type,address_index "
                                                       " from hd_account_addresses where address=?", outItem.outAddress];
            int tmpHDAccountId = -1;
            int tmpPathType = 0;
            int tmpAddressIndex = 0;
            success = success && rs != nil;
            if ([rs nextWithError:&error]) {
                tmpHDAccountId = [rs intForColumnIndex:0];
                tmpPathType = [rs intForColumnIndex:1];
                tmpAddressIndex = [rs intForColumnIndex:2];
            }
            [rs close];
            if (tmpHDAccountId > 0) {
                success = success && [db executeUpdate:@"update hd_account_addresses set is_issued=? "
                                          " where hd_account_id=? and path_type=? and address_index<=?"
                        , @(1), @(tmpHDAccountId), @(tmpPathType), @(tmpAddressIndex)];
            }
        }

        sql = @"select tx_hash from ins where prev_tx_hash=? and prev_out_sn=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:txItem.txHash]
                , @(outItem.outSn)];
        success = success && rs != nil;
        if ([rs nextWithError:&error]) {
            if (outItem.outAddress != nil) {
                [addressesTxsRels addObject:@[outItem.outAddress, [[rs stringForColumn:@"tx_hash"] base58ToData]]];
            }
            sql = @"update outs set out_status=? where tx_hash=? and out_sn=?";
            success = success && [db executeUpdate:sql, @(spent), [NSString base58WithData:txItem.txHash], @(outItem.outSn)];
        }
        [rs close];
    }

    for (NSArray *array in addressesTxsRels) {
        sql = @"insert or ignore into addresses_txs(address, tx_hash) values(?,?)";
        success = success && [db executeUpdate:sql, array[0], [NSString base58WithData:array[1]]];
    }

    if (success && !error && [db commit]) return YES;
    [db rollback];
    return NO;
}

- (void)addTxs:(NSArray *)txs {
    [self addTxs:txs forHDAccount:nil];
}

- (void)addTxs:(NSArray *)txs forHDAccount:(BTHDAccount *)account {
    __block BTHDAccount *spendOwner = nil;
    // need update out\'s status in this.
    // need maintain relation table addresses_txs
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        // insert tx record
        [db beginTransaction];
        for (BTTx *txItem in txs) {
//            NSSet *addressSet = [[BTHDAccountAddressProvider instance] getBelongHDAccountAddressesFromDb:db addressList:[txItem getOutAddressList]];
//            for (BTOut *out in txItem.outs) {
//                if ([addressSet containsObject:out.outAddress]) {
//                    out.hdAccountId = [[[BTAddressManager instance] hdAccount] getHDAccountId];
//                } else {
//                    out.hdAccountId = -1;
//                }
//            }
            NSNumber *blockNo = nil;
            if (txItem.blockNo != TX_UNCONFIRMED) {
                blockNo = @(txItem.blockNo);
            }
            NSString *sql = @"insert or ignore into txs(block_no, tx_hash, source, tx_ver, tx_locktime, tx_time) values(?,?,?,?,?,?)";
            bool success = [db executeUpdate:sql, blockNo, [NSString base58WithData:txItem.txHash]
                    , @(txItem.source), @(txItem.txVer), @(txItem.txLockTime), @(txItem.txTime)];
            // query in's prev out, get addresses and txs.
            // update prev out\'s status to spend
            // todo: need consider the coin base's condition in later
            NSMutableArray *addressesTxsRels = [NSMutableArray new];
            for (BTIn *inItem in txItem.ins) {
                sql = @"select out_address from outs where tx_hash=? and out_sn=?";
                FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:inItem.prevTxHash]
                        , @(inItem.prevOutSn)];
                while ([rs next]) {
                    if (![rs columnIsNull:@"out_address"]) {
                        [addressesTxsRels addObject:@[[rs stringForColumn:@"out_address"], txItem.txHash]];
                    }
                }
                [rs close];
                sql = @"insert or ignore into ins(tx_hash,in_sn,prev_tx_hash,prev_out_sn,in_signature,in_sequence) values(?,?,?,?,?,?)";
                NSString *inSignature = nil;
                if (inItem.inSignature != (id) [NSNull null]) {
                    inSignature = [NSString base58WithData:inItem.inSignature];
                }
                success = [db executeUpdate:sql, [NSString base58WithData:inItem.txHash]
                        , @(inItem.inSn), [NSString base58WithData:inItem.prevTxHash]
                        , @(inItem.prevOutSn), inSignature, @(inItem.inSequence)];
            }

            // insert outs and get the out\'s addresses
            for (BTOut *outItem in txItem.outs) {
                // A late history page must not make an output spent by a live transaction available again.
                BOOL available = outItem.outStatus == unspent || outItem.outStatus == reloadUnspent;
                sql = @"insert or replace into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                       "values(?,?,?,?,case when ? and exists (select 1 from ins where prev_tx_hash=?1 and prev_out_sn=?2) "
                       "then ? else ? end,?,?)";
                NSNumber *hdAccountId = nil;
                if (outItem.hdAccountId > -1) {
                    hdAccountId = @(outItem.hdAccountId);
                }
                success = [db executeUpdate:sql, [NSString base58WithData:outItem.txHash]
                        , @(outItem.outSn), [NSString base58WithData:outItem.outScript]
                        , @(outItem.outValue), @(available), @(spent), @(outItem.outStatus)
                        , outItem.outAddress, hdAccountId];
                if (outItem.outAddress != nil) {
                    [addressesTxsRels addObject:@[outItem.outAddress, txItem.txHash]];
                }

                // The importing account computes its own delta when it posts the notification.
                BTHDAccount *owner = outItem.monitoredSpendOwner;
                if (owner && owner != account) {
                    spendOwner = owner;
                } else if (outItem.hdAccountId > -1 && !outItem.supplementalSpend) {
                    // update hd account address 's issued
                    FMResultSet *rs = [db executeQuery:@"select hd_account_id,path_type,address_index "
                                                  " from hd_account_addresses where address=?", outItem.outAddress];
                    int tmpHDAccountId = -1;
                    int tmpPathType = 0;
                    int tmpAddressIndex = 0;
                    if ([rs next]) {
                        tmpHDAccountId = [rs intForColumnIndex:0];
                        tmpPathType = [rs intForColumnIndex:1];
                        tmpAddressIndex = [rs intForColumnIndex:2];
                    }
                    [rs close];
                    if (tmpHDAccountId > 0) {
                        [db executeUpdate:@"update hd_account_addresses set is_issued=? "
                                                  " where hd_account_id=? and path_type=? and address_index=?"
                                , @(1), @(tmpHDAccountId), @(tmpPathType), @(tmpAddressIndex)];
                    }
                }

                sql = @"select tx_hash from ins where prev_tx_hash=? and prev_out_sn=?";
                FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:txItem.txHash]
                        , @(outItem.outSn)];
                if ([rs next]) {
                    if (outItem.outAddress != nil) {
                        [addressesTxsRels addObject:@[outItem.outAddress, [[rs stringForColumn:@"tx_hash"] base58ToData]]];
                    }
                }
                [rs close];
            }

            for (NSArray *array in addressesTxsRels) {
                sql = @"insert or ignore into addresses_txs(address, tx_hash) values(?,?)";
                [db executeUpdate:sql, array[0], [NSString base58WithData:array[1]]];
            }
        }
        if (![db commit]) spendOwner = nil;
    }];
    // Balance queries use the same queue, so run only after leaving the write.
    [spendOwner updateBalance];
}

- (void)remove:(NSData *)txHash; {
    // need remove txs that relay to this tx
    NSString *tx = [NSString base58WithData:txHash];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSMutableArray *txHashes = [NSMutableArray new];
        NSMutableSet *needRemoveTxHashes = [NSMutableSet new];
        [txHashes addObject:tx];
        while ([txHashes count] > 0) {
            NSString *thisHash = (NSString *) txHashes[0];
            [txHashes removeObjectAtIndex:0];
            [needRemoveTxHashes addObject:thisHash];
            NSArray *children = [self _getRelayTx:thisHash andDb:db];
            if (!children) return;
            [txHashes addObjectsFromArray:children];
        }

        if (![db beginTransaction]) return;
        for (NSString *each in needRemoveTxHashes) {
            if (![self _removeSingleTx:each andDb:db]) {
                [db rollback];
                return;
            }
        }
        if (![db commit]) [db rollback];
    }];
}

- (NSArray *)_getRelayTx:(NSString *)txHash andDb:(FMDatabase *)db; {
    NSString *relayTx = @"select distinct tx_hash from ins where prev_tx_hash=?";
    FMResultSet *rs = [db executeQuery:relayTx, txHash];
    NSMutableArray *relayTxHashes = [NSMutableArray new];
    if (!rs) return nil;
    NSError *error = nil;
    while ([rs nextWithError:&error]) {
        [relayTxHashes addObject:[rs stringForColumn:@"tx_hash"]];
    }
    [rs close];
    return error ? nil : relayTxHashes;
}

- (BOOL)_removeSingleTx:(NSString *)tx andDb:(FMDatabase *)db; {
    NSString *deleteTx = @"delete from txs where tx_hash=?";
    NSString *deleteIn = @"delete from ins where tx_hash=?";
    NSString *deleteOut = @"delete from outs where tx_hash=?";
    NSString *deleteAddressesTx = @"delete from addresses_txs where tx_hash=?";
    NSString *inSql = @"select prev_tx_hash,prev_out_sn from ins where tx_hash=?";
    // may be two in use the same out when double spent and both of two tx are not confirmed.
    NSString *existOtherIn = @"select count(0) cnt from ins where prev_tx_hash=? and prev_out_sn=?";
    NSString *updatePrevOut = @"update outs set out_status=? where tx_hash=? and out_sn=?";
    FMResultSet *rs = [db executeQuery:inSql, tx];
    if (!rs) return NO;
    NSError *error = nil;
    NSMutableArray *needUpdateOuts = [NSMutableArray new];
    while ([rs nextWithError:&error]) {
        NSString *prev_tx_hash = [rs stringForColumn:@"prev_tx_hash"];
        NSNumber *prev_out_sn = @([rs intForColumn:@"prev_out_sn"]);
        [needUpdateOuts addObject:@[prev_tx_hash, prev_out_sn]];
    }
    [rs close];

    if (error || ![db executeUpdate:deleteAddressesTx, tx] || ![db executeUpdate:deleteOut, tx] ||
        ![db executeUpdate:deleteIn, tx] || ![db executeUpdate:deleteTx, tx]) return NO;
    for (NSArray *array in needUpdateOuts) {
        rs = [db executeQuery:existOtherIn, array[0], array[1]];
        BOOL read = [rs next];
        BOOL unspentOutput = read && [rs intForColumn:@"cnt"] == 0;
        [rs close];
        if (!read || (unspentOutput && ![db executeUpdate:updatePrevOut, @(unspent), array[0], array[1]])) return NO;
    }
    return YES;
}

- (bool)isTxDoubleSpendWithConfirmedTx:(BTTx *)tx; {
    __block bool result = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        // check if double spend with confirmed tx
        NSString *sql = @"select count(0) from ins a, txs b where a.tx_hash=b.tx_hash"
                " and b.block_no is not null"
                " and a.prev_tx_hash=? and a.prev_out_sn=?";
        FMResultSet *rs = nil;
        for (BTIn *inItem in tx.ins) {
            rs = [db executeQuery:sql, inItem.prevTxHash, @(inItem.prevOutSn)];
            if ([rs next] && [rs intForColumnIndex:0] > 0) {
                result = YES;
                [rs close];
                return;
            }
            [rs close];
        }
    }];
    return result;
}

- (NSArray *)getInAddresses:(BTTx *)tx {
    __block NSArray *addresses = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        addresses = [self getInAddresses:tx inDatabase:db];
    }];
    return addresses;
}

- (NSArray *)getInAddresses:(BTTx *)tx inDatabase:(FMDatabase *)db {
    NSMutableArray *found = [NSMutableArray array];
    for (BTIn *input in tx.ins) {
        FMResultSet *rs = [db executeQuery:@"select out_address from outs where tx_hash=? and out_sn=?",
                           [NSString base58WithData:input.prevTxHash], @(input.prevOutSn)];
        if (!rs) return nil;
        NSError *error = nil;
        if ([rs nextWithError:&error] && ![rs columnIndexIsNull:0]) [found addObject:[rs stringForColumnIndex:0]];
        [rs close];
        if (error) return nil;
    }
    return found;
}

- (bool)isAddress:(NSString *)address containsTx:(BTTx *)txItem; {
    __block bool result = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        // check if double spend with confirmed tx
        NSString *sql = @"select count(0) from ins a, txs b where a.tx_hash=b.tx_hash"
                " and b.block_no is not null"
                " and a.prev_tx_hash=? and a.prev_out_sn=?";
        FMResultSet *rs = nil;
        for (BTIn *inItem in txItem.ins) {
            rs = [db executeQuery:sql, inItem.prevTxHash, @(inItem.prevOutSn)];
            if ([rs next] && [rs intForColumnIndex:0] > 0) {
                result = NO;
                [rs close];
                return;
            }
            [rs close];
        }

        sql = @"select count(0) from addresses_txs where tx_hash=? and address=?";
        rs = [db executeQuery:sql, [NSString base58WithData:txItem.txHash], address];
        int count = 0;
        if ([rs next]) {
            count = [rs intForColumnIndex:0];
        }
        [rs close];
        if (count) {
            result = YES;
            return;
        }
        sql = @"select count(0) from outs where tx_hash=? and out_sn=? and out_address=?";
        for (BTIn *inItem in txItem.ins) {
            rs = [db executeQuery:sql, [NSString base58WithData:inItem.prevTxHash], @(inItem.prevOutSn), address];
            count = 0;
            if ([rs next]) {
                count = [rs intForColumnIndex:0];
            }
            [rs close];
            if (count) {
                result = YES;
                return;
            }
        }

    }];
    return result;
}

- (void)confirmTx:(NSArray *)txHashes withBlockNo:(int)blockNo {
    if (blockNo == TX_UNCONFIRMED) return;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        if (![db beginTransaction]) return;
        if (![self confirmTx:txHashes withBlockNo:blockNo inDatabase:db] || ![db commit]) [db rollback];
    }];
}

- (BOOL)confirmTx:(NSArray *)txHashes withBlockNo:(int)blockNo inDatabase:(FMDatabase *)db {
    NSString *conflicts = @"select a.tx_hash from ins a, ins b where a.prev_tx_hash=b.prev_tx_hash "
                           "and a.prev_out_sn=b.prev_out_sn and a.tx_hash<>b.tx_hash and b.tx_hash=?";
    for (NSData *txHash in txHashes) {
        NSString *hash = [NSString base58WithData:txHash];
        if (![db executeUpdate:@"update txs set block_no=? where tx_hash=? and block_no is not ?",
                @(blockNo), hash, @(blockNo)]) return NO;
        if (!db.changes) continue;

        FMResultSet *rs = [db executeQuery:conflicts, hash];
        if (!rs) return NO;
        NSMutableArray *pending = [NSMutableArray array];
        NSError *error = nil;
        while ([rs nextWithError:&error]) [pending addObject:[rs stringForColumnIndex:0]];
        [rs close];
        if (error) return NO;
        NSMutableSet *toRemove = [NSMutableSet set];
        while (pending.count) {
            NSString *conflict = pending.lastObject;
            [pending removeLastObject];
            if ([toRemove containsObject:conflict]) continue;
            [toRemove addObject:conflict];
            NSArray *children = [self _getRelayTx:conflict andDb:db];
            if (!children) return NO;
            [pending addObjectsFromArray:children];
        }
        for (NSString *conflict in toRemove) {
            if (![self _removeSingleTx:conflict andDb:db]) return NO;
        }
    }
    return [db executeUpdate:@"update txs set tx_time=(select block_time from blocks where block_no=? and is_main=1) "
                             "where block_no=? and tx_time>(select block_time from blocks where block_no=? and is_main=1)",
                             @(blockNo), @(blockNo), @(blockNo)];
}

- (void)unConfirmTxByBlockNo:(int)blockNo; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        [db beginTransaction];
        NSString *sql = @"update txs set block_no=null where block_no>=?";
        [db executeUpdate:sql, @(blockNo)];
        [db commit];
    }];
}

- (NSArray *)getPrevUnspendTxsWithAddress:(NSString *)address outs:(NSArray *)outs {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *unspendOutSql = @"select a.*,b.tx_ver,b.tx_locktime,b.tx_time,b.block_no,b.source,ifnull(b.block_no,0)*a.out_value coin_depth "
        "from outs a,txs b where a.tx_hash=b.tx_hash"
        " and a.out_address=?";
        FMResultSet *rs = [db executeQuery:unspendOutSql, address];
        while ([rs next]) {
            BTOut *outItem = [BTTxHelper formatOut:rs];
            if ([outs containsObject:outItem]) {
                BTTx *txItem = [BTTxHelper format:rs];
                outItem.coinDepth = [rs unsignedLongLongIntForColumn:@"coin_depth"];
                txItem.outs = [NSMutableArray new];
                [txItem.outs addObject:outItem];
                outItem.tx = txItem;
                [result addObject:txItem];
            }
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getUnspendTxWithAddress:(NSString *)address; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *unspendOutSql = @"select a.*,b.tx_ver,b.tx_locktime,b.tx_time,b.block_no,b.source,ifnull(b.block_no,0)*a.out_value coin_depth "
                "from outs a,txs b where a.tx_hash=b.tx_hash"
                " and a.out_address=? and (a.out_status=? or a.out_status=?)";
        FMResultSet *rs = [db executeQuery:unspendOutSql, address, @(unspent), @(reloadUnspent)];
        while ([rs next]) {
            BTTx *txItem = [BTTxHelper format:rs];
            BTOut *outItem = [BTTxHelper formatOut:rs];
            outItem.coinDepth = [rs unsignedLongLongIntForColumn:@"coin_depth"];
            txItem.outs = [NSMutableArray new];
            [txItem.outs addObject:outItem];
            outItem.tx = txItem;
            [result addObject:txItem];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getPrevOutsWithAddress:(NSString *)address coin:(Coin)coin {
    NSMutableArray *outs = [NSMutableArray new];
    [outs addObjectsFromArray:[self getPrevUnSpentOutsWithAddress:address coin:coin]];
    [outs addObjectsFromArray:[self getPostSpentOutsWithAddress:address coin:coin]];
    return outs;
}

- (NSArray *)getPrevUnSpentOutsWithAddress:(NSString *)address coin:(Coin)coin {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select a.* from outs a, txs b where a.tx_hash=b.tx_hash and a.out_address=? and (a.out_status=? or a.out_status=?) and b.block_no is not null and b.block_no<?";
        FMResultSet *rs = [db executeQuery:sql, address, @(unspent), @(reloadUnspent), @([BTTx getForkBlockHeightForCoin:coin])];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatOut:rs]];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getPostSpentOutsWithAddress:(NSString *)address coin:(Coin)coin {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select a.* from outs a, txs out_b, ins i, txs b where a.tx_hash=out_b.tx_hash and a.out_sn=i.prev_out_sn and a.tx_hash=i.prev_tx_hash and a.out_address=? and b.tx_hash=i.tx_hash and (a.out_status=? or a.out_status=?) and out_b.block_no is not null and out_b.block_no<? and (b.block_no>=? or b.block_no is null)";
        uint64_t forkBlockHeight = [BTTx getForkBlockHeightForCoin:coin];
        FMResultSet *rs = [db executeQuery:sql, address, @(spent), @(reloadSpent), @(forkBlockHeight), @(forkBlockHeight)];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatOut:rs]];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getUnspendOutWithAddress:(NSString *)address; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *unspendOutSql = @"select a.* from outs a,txs b where a.tx_hash=b.tx_hash and b.block_no is null"
                " and a.out_address=? and (a.out_status=? or a.out_status=?)";
        FMResultSet *rs = [db executeQuery:unspendOutSql, address, @(unspent), @(reloadUnspent)];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatOut:rs]];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getUnSpendOutCanSpendWithAddress:(NSString *)address; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *confirmedOutSql = @"select a.*,b.block_no*a.out_value coin_depth from outs a,txs b where a.tx_hash=b.tx_hash and b.block_no is not null"
                " and a.out_address=? and (a.out_status=? or a.out_status=?)";
        NSString *selfOutSql = @"select a.* from outs a,txs b where a.tx_hash=b.tx_hash and b.block_no is null"
                " and a.out_address=? and (a.out_status=? or a.out_status=?) and b.source>=?";
        FMResultSet *rs = [db executeQuery:confirmedOutSql, address, @(unspent), @(reloadUnspent)];
        while ([rs next]) {
            BTOut *outItem = [BTTxHelper formatOut:rs];
            outItem.coinDepth = [rs unsignedLongLongIntForColumn:@"coin_depth"];
            [result addObject:outItem];
        }
        [rs close];
        rs = [db executeQuery:selfOutSql, address, @(unspent), @(reloadUnspent), @1];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatOut:rs]];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getUnSpendOutButNotConfirmWithAddress:(NSString *)address; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *selfOutSql = @"select a.* from outs a,txs b where a.tx_hash=b.tx_hash and b.block_no is null"
                " and a.out_address=? and (a.out_status=? or a.out_status=?) and b.source=?";
        FMResultSet *rs = [db executeQuery:selfOutSql, address, @(unspent), @(reloadUnspent), @0];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatOut:rs]];
        }
        [rs close];
    }];
    return result;
}

- (uint32_t)txCount:(NSString *)address {
    __block uint32_t result = 0;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select count(*) from addresses_txs  where address=? ";
        FMResultSet *rs = [db executeQuery:sql, address];
        if ([rs next]) {
            result = (uint32_t) [rs intForColumnIndex:0];
        }
        [rs close];

    }];
    return result;
}

- (void)txSentBySelfHasSaw:(NSData *)txHash; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"update txs set source=source+1 where tx_hash=? and source>=?";
        [db executeUpdate:sql, [NSString base58WithData:txHash], @(1)];
    }];
}

- (NSArray *)getOuts; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select a.* from outs a";
        FMResultSet *rs = [db executeQuery:sql];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatOut:rs]];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getUnSpentOuts; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select a.* from outs a where (a.out_status=? or a.out_status=?)";
        FMResultSet *rs = [db executeQuery:sql, @(unspent), @(reloadUnspent)];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatOut:rs]];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getRelatedIn:(NSString *)address; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select ins.* from ins,addresses_txs "
                "where ins.tx_hash=addresses_txs.tx_hash and addresses_txs.address=? ";
        FMResultSet *rs = [db executeQuery:sql, address];
        while ([rs next]) {
            [result addObject:[BTTxHelper formatIn:rs]];
        }
        [rs close];
    }];
    return result;
}

- (NSArray *)getRecentlyTxsByAddress:(NSString *)address andGreaterThanBlockNo:(int)blockNo andLimit:(int)limit; {
    __block NSMutableArray *txs = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        txs = [NSMutableArray new];
        NSMutableDictionary *txDict = [NSMutableDictionary new];
        NSString *sql = @"select b.* from addresses_txs a, txs b where a.tx_hash=b.tx_hash and a.address=? "
                "and ((b.block_no is null) or (b.block_no is not null and b.block_no>?)) "
                "order by ifnull(b.block_no,4294967295) desc, b.tx_time desc "
                "limit %d ";
        FMResultSet *rs = [db executeQuery:[NSString stringWithFormat:sql, limit], address, @(blockNo)];
        while ([rs next]) {
            BTTx *txItem = [BTTxHelper format:rs];
            txItem.ins = [NSMutableArray new];
            txItem.outs = [NSMutableArray new];
            [txs addObject:txItem];
            txDict[txItem.txHash] = txItem;
        }
        [rs close];

        for (BTTx *txItem in txs) {
            sql = @"select * from ins where tx_hash=? order by in_sn";
            rs = [db executeQuery:sql, [NSString base58WithData:txItem.txHash]];
            while ([rs next]) {
                BTIn *inItem = [BTTxHelper formatIn:rs];
                [txItem.ins addObject:inItem];
                inItem.tx = txItem;
            }
            [rs close];

            sql = @"select * from outs where tx_hash=? order by out_sn";
            rs = [db executeQuery:sql, [NSString base58WithData:txItem.txHash]];
            while ([rs next]) {
                BTOut *outItem = [BTTxHelper formatOut:rs];
                [txItem.outs addObject:outItem];
                outItem.tx = txItem;
            }
            [rs close];
        }
    }];
    return txs;
}

- (NSArray *)txInValues:(NSData *)txHash; {
    __block NSMutableArray *result = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select b.out_value "
                "from ins a left outer join outs b on a.prev_tx_hash=b.tx_hash and a.prev_out_sn=b.out_sn "
                "where a.tx_hash=?";
        FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:txHash]];
        while ([rs next]) {
            if ([rs columnIsNull:@"out_value"]) {
                [result addObject:[NSNull null]];
            } else {
                [result addObject:@([rs unsignedLongLongIntForColumn:@"out_value"])];
            }
        }
        [rs close];
    }];
    return result;
}

- (NSDictionary *)getTxDependencies:(BTTx *)txItem; {
    __block NSMutableDictionary *result = [NSMutableDictionary new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        for (BTIn *in in txItem.ins) {
            BTTx *tx;
            NSString *txHashStr = [NSString base58WithData:in.txHash];
            NSString *sql = @"select * from txs where tx_hash=?";
            FMResultSet *rs = [db executeQuery:sql, txHashStr];
            if ([rs next]) {
                tx = [BTTxHelper format:rs];
                [rs close];
            } else {
                [rs close];
                continue;
            }
            tx.ins = [NSMutableArray new];
            tx.outs = [NSMutableArray new];
            sql = @"select * from ins where tx_hash=? order by in_sn";
            rs = [db executeQuery:sql, txHashStr];
            while ([rs next]) {
                BTIn *inItem = [BTTxHelper formatIn:rs];
                [tx.ins addObject:inItem];
                inItem.tx = tx;
            }
            [rs close];

            sql = @"select * from outs where tx_hash=? order by out_sn";
            rs = [db executeQuery:sql, txHashStr];
            while ([rs next]) {
                BTOut *outItem = [BTTxHelper formatOut:rs];
                [tx.outs addObject:outItem];
                outItem.tx = tx;
            }
            [rs close];
            result[tx.txHash] = tx;
        }
    }];
    return result;
}

- (void)clearAllTx {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        [db beginTransaction];
        [[BTDatabaseManager instance] rebuildTxDb:db];
        [db commit];
    }];
}

- (BTOut *)getOutByTxHash:(NSData *)txHash andOutSn:(int)outSn; {
    __block BTOut *result = nil;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *outSql = @"select * from outs where tx_hash=? and out_sn=?";
        FMResultSet *rs = [db executeQuery:outSql, [NSString base58WithData:txHash], @(outSn)];
        while ([rs next]) {
            result = [BTTxHelper formatOut:rs];
        }
        [rs close];
    }];
    return result;
}

- (void)completeInSignatureWithIns:(NSArray *)ins; {
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *updateSql = @"update ins set in_signature=? where tx_hash=? and in_sn=? and ifnull(in_signature,'')=''";
        [db beginTransaction];
        for (BTIn *in in ins) {
            [db executeUpdate:updateSql, [NSString base58WithData:in.inSignature]
                    , [NSString base58WithData:in.txHash], @(in.inSn)];
        }
        [db commit];
    }];
}

- (uint32_t)needCompleteInSignature:(NSString *)address; {
    __block uint32_t result = 0;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select max(txs.block_no) from outs,ins,txs where outs.out_address=? "
                "and ins.prev_tx_hash=outs.tx_hash and ins.prev_out_sn=outs.out_sn "
                "and ifnull(ins.in_signature,'')='' and txs.tx_hash=ins.tx_hash";
        FMResultSet *rs = [db executeQuery:sql, address];
        if ([rs next]) {
            result = (uint32_t) [rs intForColumnIndex:0];
        }
        [rs close];
    }];
    return result;
}

- (uint64_t)getConfirmedBalanceWithAddress:(NSString *)address; {
    __block uint64_t sum = 0;
    NSString *sql = @"select ifnull(sum(a.out_value),0) sum from outs a,txs b where a.tx_hash=b.tx_hash "
            " and a.out_address=? and (a.out_status=? or a.out_status=?) and b.block_no is not null";
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        FMResultSet *rs = [db executeQuery:sql, address, @(unspent), @(reloadUnspent)];
        if ([rs next]) {
            sum = (uint64_t) [rs longLongIntForColumnIndex:0];
        }
        [rs close];
    }];
    return sum;
}

- (NSArray *)getUnconfirmedTxWithAddress:(NSString *)address; {
    __block NSMutableArray *txList = [NSMutableArray new];
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSMutableDictionary *txDict = [NSMutableDictionary new];
        NSString *sql = @"select b.* from addresses_txs a, txs b "
                " where a.tx_hash=b.tx_hash and a.address=? and b.block_no is null "
                " order by b.block_no desc";
        FMResultSet *rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTTx *tx = [BTTxHelper format:rs];
            tx.ins = [NSMutableArray new];
            tx.outs = [NSMutableArray new];
            [txList addObject:tx];
            txDict[tx.txHash] = tx;
        }
        [rs close];

        sql = @"select b.tx_hash,b.in_sn,b.prev_tx_hash,b.prev_out_sn "
                " from addresses_txs a, ins b, txs c "
                " where a.tx_hash=b.tx_hash and b.tx_hash=c.tx_hash and c.block_no is null and a.address=? "
                " order by b.tx_hash ,b.in_sn";
        rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTIn *in = [BTTxHelper formatIn:rs];
            BTTx *tx = txDict[in.txHash];
            if (tx != nil) {
                [tx.ins addObject:in];
            }
        }
        [rs close];

        sql = @"select b.* "
                " from addresses_txs a, outs b, txs c "
                " where a.tx_hash=b.tx_hash and b.tx_hash=c.tx_hash and c.block_no is null and a.address=? "
                " order by b.tx_hash,b.out_sn";
        rs = [db executeQuery:sql, address];
        while ([rs next]) {
            BTOut *out = [BTTxHelper formatOut:rs];
            BTTx *tx = txDict[out.txHash];
            if (tx != nil) {
                [tx.outs addObject:out];
            }
        }
        [rs close];
    }];
    return txList;
}

- (uint64_t)getTotalReceiveWithAddress:(NSString *)address; {
    __block uint64_t result = 0;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        NSString *sql = @"select sum(aa.receive-ifnull(bb.send,0)) sum"
                "  from (select a.tx_hash,sum(a.out_value) receive "
                "    from outs a where a.out_address=?"
                "    group by a.tx_hash) aa LEFT OUTER JOIN "
                "  (select b.tx_hash,sum(a.out_value) send"
                "    from outs a, ins b"
                "    where a.tx_hash=b.prev_tx_hash and a.out_sn=b.prev_out_sn and a.out_address=?"
                "    group by b.tx_hash) bb on aa.tx_hash=bb.tx_hash "
                "  where aa.receive>ifnull(bb.send, 0)";
        FMResultSet *rs = [db executeQuery:sql, address, address];
        if ([rs next]) {
            result = (uint64_t) [rs longLongIntForColumnIndex:0];
        }
        [rs close];
    }];
    return result;
}

- (NSData *)isIdentify:(BTTx *)tx; {
    NSMutableSet *result = [NSMutableSet new];
    NSString *sql = @"select tx_hash from ins where prev_tx_hash=? and prev_out_sn=?";
    for (BTIn *eachIn in tx.ins) {
        NSMutableSet *each = [NSMutableSet new];
        [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
            FMResultSet *rs = [db executeQuery:sql, [NSString base58WithData:eachIn.prevTxHash], [NSNumber numberWithInt:eachIn.prevOutSn]];
            while ([rs next]) {
                [each addObject:[rs stringForColumnIndex:0]];
            }
            [rs close];
        }];
        [each removeObject:[NSString base58WithData:tx.txHash]];
        [result intersectSet:each];
        if (result.count == 0) {
            break;
        }
    }
    if (result.count) {
        return nil;
    } else {
        return [[result anyObject] base58ToData];
    }
}
@end
