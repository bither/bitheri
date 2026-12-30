//
//  BTAddressManager.m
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

#import "BTAddressManager.h"
#import "BTUtils.h"
#import "BTTxProvider.h"
#import "BTIn.h"
#import "BTQRCodeUtil.h"
#import "BTAddressProvider.h"
#import "BTHDAccountProvider.h"
#import "BTHDAccountAddressProvider.h"
#import "BTHDAccountCold.h"

@interface BTAddressManager () <BTHDMAddressChangeDelegate> {
    BTHDMKeychain *_hdmKeychain;
    BTHDAccount *_hdAccountHot;
    BTHDAccount *_hdAccountMonitored;
}

@end

@implementation BTAddressManager {
    NSCondition *tc;
}

+ (instancetype)instance; {
    static id singleton = nil;
    static dispatch_once_t onceToken = 0;
    dispatch_once(&onceToken, ^{
        singleton = [self new];
    });

    return singleton;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    tc = [NSCondition new];
    self.isReady = NO;
    _privKeyAddresses = [NSMutableArray new];
    _watchOnlyAddresses = [NSMutableArray new];
    _trashAddresses = [NSMutableArray new];
    _addressesSet = [NSMutableSet new];
    _creationTime = [[NSDate new] timeIntervalSince1970];
    return self;
}

- (void)initAddress {
    if (self.isReady) {
        return;
    }
    [tc lock];
    NSArray *allAddresses = [[BTAddressProvider instance] getAddresses];
    for (BTAddress *address in allAddresses) {
        if (address.hasPrivKey && !address.isTrashed) {
            [_privKeyAddresses addObject:address];
            [_addressesSet addObject:address.address];
        } else if (address.hasPrivKey && address.isTrashed) {
            [_trashAddresses addObject:address];
        } else {
            [_watchOnlyAddresses addObject:address];
            [_addressesSet addObject:address.address];
        }
    }
    [_privKeyAddresses sortUsingComparator:^NSComparisonResult(id obj1, id obj2) {
        if ([obj1 sortTime] > [obj2 sortTime]) return NSOrderedAscending;
        if ([obj1 sortTime] < [obj2 sortTime]) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    [_watchOnlyAddresses sortUsingComparator:^NSComparisonResult(id obj1, id obj2) {
        if ([obj1 sortTime] > [obj2 sortTime]) return NSOrderedAscending;
        if ([obj1 sortTime] < [obj2 sortTime]) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    [_trashAddresses sortUsingComparator:^NSComparisonResult(id obj1, id obj2) {
        if ([obj1 sortTime] > [obj2 sortTime]) return NSOrderedAscending;
        if ([obj1 sortTime] < [obj2 sortTime]) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    [self initHDMKeychain];
    [self initHDAccounts];
    [self initAliasAndVanity];
    self.isReady = YES;
    [tc signal];
    [tc unlock];
    dispatch_sync(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressManagerIsReady
                                                            object:nil userInfo:nil];
    });
}

- (void)initHDAccounts {
    if ([BTSettings instance].getAppMode == HOT) {
        NSArray *seeds = [[BTHDAccountProvider instance] getHDAccountSeeds];
        for (NSNumber *seedId in seeds) {
            if (!_hdAccountHot && [[BTHDAccountProvider instance] hasMnemonicSeed:seedId.intValue]) {
                _hdAccountHot = [[BTHDAccount alloc] initWithSeedId:seedId.intValue];
            } else if (!_hdAccountMonitored && ![[BTHDAccountProvider instance] hasMnemonicSeed:seedId.intValue]) {
                _hdAccountMonitored = [[BTHDAccount alloc] initWithSeedId:seedId.intValue];
            }
        }
    }
}

- (void)initHDMKeychain {
    NSArray *seeds = [[BTAddressProvider instance] getHDSeedIds];
    if (seeds.count > 0) {
        self.hdmKeychain = [[BTHDMKeychain alloc] initWithSeedId:((NSNumber *) seeds[0]).intValue];
    }
}

- (void)initAliasAndVanity {
    NSDictionary *aliases = [[BTAddressProvider instance] getAliases];
    NSDictionary *vanityAddresses = [[BTAddressProvider instance] getVanityAddresses];
    if (aliases.count == 0 && vanityAddresses.count == 0) {
        return;
    }
    if (_privKeyAddresses && _privKeyAddresses.count > 0) {
        for (BTAddress *address in _privKeyAddresses) {
            NSString *addressStr = address.address;
            if ([[aliases allKeys] containsObject:addressStr]) {
                address.alias = [aliases objectForKey:addressStr];
            }
            if ([[vanityAddresses allKeys] containsObject:addressStr]) {
                address.vanityLen = [[vanityAddresses objectForKey:addressStr] integerValue];
            }
        }
    }
    if (_watchOnlyAddresses && _watchOnlyAddresses.count > 0) {
        for (BTAddress *address in _watchOnlyAddresses) {
            NSString *addressStr = address.address;
            if ([[aliases allKeys] containsObject:addressStr]) {
                address.alias = [aliases objectForKey:addressStr];
            }
            if ([[vanityAddresses allKeys] containsObject:addressStr]) {
                address.vanityLen = [[vanityAddresses objectForKey:addressStr] integerValue];
            }
        }
    }

    if (_trashAddresses && _trashAddresses.count > 0) {
        for (BTAddress *address in _trashAddresses) {
            NSString *addressStr = address.address;
            if ([[aliases allKeys] containsObject:addressStr]) {
                address.alias = [aliases objectForKey:addressStr];
            }
            if ([[vanityAddresses allKeys] containsObject:addressStr]) {
                address.vanityLen = [[vanityAddresses objectForKey:addressStr] integerValue];
            }
        }
    }

    if (_hdmKeychain && _hdmKeychain.allCompletedAddresses.count > 0) {
        for (BTAddress *address in _hdmKeychain.allCompletedAddresses) {
            if ([[aliases allKeys] containsObject:address.address]) {
                address.alias = [aliases objectForKey:address.address];
            }
        }
    }

}

- (NSInteger)addressCount {
    return [[self privKeyAddresses] count] + [[self watchOnlyAddresses] count] + (self.hasHDMKeychain ? self.hdmKeychain.addresses.count : 0);
}

- (BOOL)noAddress {
    NSMutableArray *allAddresses = [self allAddresses];
    return (allAddresses == NULL || allAddresses.count == 0) && ![self hasHDAccountHot] && ![self hasHDAccountMonitored] && ![self hasHDAccountCold];
}

- (NSMutableArray *)privKeyAddresses {
    if (self.isReady) {
        return _privKeyAddresses;
    }
    [tc lock];
    if (!self.isReady) {
        [tc wait];
    }
    [tc unlock];
    return _privKeyAddresses;
}

- (NSMutableArray *)watchOnlyAddresses {
    if (self.isReady) {
        return _watchOnlyAddresses;
    }
    [tc lock];
    if (!self.isReady) {
        [tc wait];
    }
    [tc unlock];
    return _watchOnlyAddresses;
}

- (NSMutableArray *)trashAddresses {
    if (self.isReady) {
        return _trashAddresses;
    }
    [tc lock];
    if (!self.isReady) {
        [tc wait];
    }
    [tc unlock];
    return _trashAddresses;

}

- (NSMutableSet *)addressesSet {
    if (self.isReady) {
        return _addressesSet;
    }
    [tc lock];
    if (!self.isReady) {
        [tc wait];
    }
    [tc unlock];
    return _addressesSet;
}

- (void)addAddress:(BTAddress *)address {
    DDLogDebug(@"addAddress %@ ,hasPrivKey %d", address.address, address.hasPrivKey);

    if (address.hasPrivKey) {
        address.sortTime = [self getPrivKeySortTime];
        [[BTAddressProvider instance] addAddress:address];
        [self.privKeyAddresses insertObject:address atIndex:0];
        [self.addressesSet addObject:address.address];
    } else {
        address.sortTime = [self getWatchOnlySortTime];
        [[BTAddressProvider instance] addAddress:address];
        [self.watchOnlyAddresses insertObject:address atIndex:0];
        [self.addressesSet addObject:address.address];
    }

}

- (void)stopMonitor:(BTAddress *)address {
    DDLogDebug(@"stopMonitor %@ ,hasPrivKey %d", address.address, address.hasPrivKey);
    [[BTAddressProvider instance] removeWatchOnlyAddress:address];
//    [address removeWatchOnly];
    [self.watchOnlyAddresses removeObject:address];
    [self.addressesSet removeObject:address.address];
}

- (void)trashPrivKey:(BTAddress *)address; {
    if (address.hasPrivKey && address.balance == 0) {
        DDLogDebug(@"trash priv key %@", address.address);
        [[BTAddressProvider instance] trashPrivKeyAddress:address];
        [self.privKeyAddresses removeObject:address];
        [self.addressesSet removeObject:address.address];
        [self.trashAddresses addObject:address];
    }
}

- (void)restorePrivKey:(BTAddress *)address; {
    if (address.hasPrivKey) {
        DDLogDebug(@"restore priv key %@", address.address);
        address.sortTime = [self getPrivKeySortTime];
        address.isTrashed = NO;
        address.isSyncComplete = NO;
        [address updateCache];
        [[BTAddressProvider instance] restorePrivKeyAddress:address];
        [self.privKeyAddresses insertObject:address atIndex:0];
        [self.addressesSet addObject:address.address];
        [self.trashAddresses removeObject:address];
    }
}

- (NSMutableArray *)allAddresses {
    NSMutableArray *allAddresses = [NSMutableArray new];
    [allAddresses addObjectsFromArray:self.privKeyAddresses];
    [allAddresses addObjectsFromArray:self.watchOnlyAddresses];
    if (self.hasHDMKeychain) {
        [allAddresses addObjectsFromArray:self.hdmKeychain.addresses];
    }
    return allAddresses;
}

- (long long)getPrivKeySortTime; {
    long long sortTime = (long long int) ([[NSDate new] timeIntervalSince1970] * 1000);
    if (self.privKeyAddresses.count > 0) {
        BTAddress *address = (self.privKeyAddresses)[0];
        if (sortTime < address.sortTime) {
            sortTime = address.sortTime + self.privKeyAddresses.count;
        }
    }
    return sortTime;
}

- (long long)getWatchOnlySortTime; {
    long long sortTime = (long long int) ([[NSDate new] timeIntervalSince1970] * 1000);
    if (self.watchOnlyAddresses.count > 0) {
        BTAddress *address = (self.watchOnlyAddresses)[0];
        if (sortTime < address.sortTime) {
            sortTime = address.sortTime + self.watchOnlyAddresses.count;
        }
    }
    return sortTime;
}


- (BOOL)allSyncComplete {
    BOOL allSync = YES;
    for (BTAddress *address in [self allAddresses]) {
        if (!address.isSyncComplete) {
            allSync = NO;
            break;
        }
    }
    if (allSync && self.hasHDAccountHot && !self.hdAccountHot.isSyncComplete) {
        allSync = NO;
    }
    if (allSync && self.hasHDAccountMonitored && !self.hdAccountMonitored.isSyncComplete) {
        allSync = NO;
    }
    return allSync;
}

- (BOOL)changePassphraseWithOldPassphrase:(NSString *)oldPassphrase andNewPassphrase:(NSString *)newPassphrase; {
    return [[BTAddressProvider instance] changePasswordWithOldPassword:oldPassphrase andNewPassword:newPassphrase];
}

- (BOOL)isTxRelated:(BTTx *)tx; {
    for (BTAddress *address in self.allAddresses) {
        if ([self isAddress:address.address containsTransaction:tx]) {
            return YES;
        }
    }
    tx = [[BTHDAccountAddressProvider instance] updateOutHDAccountId:tx];
    for (BTOut *out in tx.outs) {
        if (out.hdAccountId > 0) {
            return YES;
        }
    }
    NSMutableArray *addressList = [NSMutableArray new];
    [addressList addObjectsFromArray:tx.getOutAddressList];
    [addressList addObjectsFromArray:tx.getInAddresses];
    if ([[BTHDAccountAddressProvider instance] getRelatedHDAccountIdListFromAddresses:addressList].count > 0) {
        return YES;
    }
    return NO;
}

- (BOOL)isAddress:(NSString *)address containsTransaction:(BTTx *)transaction {
    for (BTOut *out in transaction.outs) {
        if ([out.outAddress isEqualToString:address]) {
            return YES;
        }
    }
    return [[BTTxProvider instance] isAddress:address containsTx:transaction];
}

- (BOOL)registerTx:(BTTx *)tx withTxNotificationType:(TxNotificationType)txNotificationType confirmed:(BOOL)confirmed {
    return [self registerTx:tx withTxNotificationType:txNotificationType confirmed:confirmed writeFailed:NULL];
}

- (BOOL)registerTx:(BTTx *)tx withTxNotificationType:(TxNotificationType)txNotificationType confirmed:(BOOL)confirmed
        writeFailed:(BOOL *)writeFailed {
    if (writeFailed) *writeFailed = NO;
    if ([[BTTxProvider instance] isTxDoubleSpendWithConfirmedTx:tx]) {
        // double spend with confirmed tx
        return false;
    }

    BOOL isRegister = NO;
    if (![[BTHDAccountAddressProvider instance] populateOutHDAccountId:tx]) {
        if (writeFailed) *writeFailed = YES;
        return NO;
    }
    NSInteger monitoredId = txNotificationType == txReceive ? self.hdAccountMonitored.getHDAccountId : 0;
    NSMutableIndexSet *missingMonitored = txNotificationType == txSend ? nil :
            [self compressReceipt:tx monitoredAccountId:monitoredId];
    NSInteger compressedAccountId = missingMonitored.count ? monitoredId : 0;
    NSMutableSet *needNotifyAddressHashSet = [NSMutableSet new];
//    NSMutableSet *needNotifyHDAccountHS = [NSMutableSet new];
    NSMutableArray *relatedAddresses = [NSMutableArray new];
//    NSMutableSet *relatedAddressesHS = [NSMutableSet new];
    NSMutableArray *needNotifyHDAccountIdHS = [NSMutableArray new];

//    if (self.hasHDAccount) {
//        [relatedAddresses addObjectsFromArray:[self.hdAccountHot getRelatedAddressesForTx:compressedTx]];
//    }

//    for (BTHDAccountAddress *hdAccountAddress in relatedAddresses) {
//        [relatedAddressesHS addObject:hdAccountAddress.address];
//    }

    for (BTOut *out in tx.outs) {
        NSString *outAddress = out.outAddress;
        if ([self.addressesSet containsObject:outAddress]) {
            [needNotifyAddressHashSet addObject:outAddress];
        }
        if (out.hdAccountId > 0) {
            [needNotifyHDAccountIdHS addObject:@(out.hdAccountId)];
        }
//        if ([relatedAddressesHS containsObject:outAddress]) {
//            [needNotifyHDAccountHS addObject:outAddress];
//        }
    }

    BTTx *txInDb = [[BTTxProvider instance] getTxDetailByTxHash:tx.txHash];
    if (txInDb != nil) {
        for (BTOut *out in txInDb.outs) {
            NSString *outAddress = out.outAddress;
            if ([needNotifyAddressHashSet containsObject:outAddress]) {
                [needNotifyAddressHashSet removeObject:outAddress];
            }

//            if ([needNotifyHDAccountHS containsObject:outAddress]) {
//                [needNotifyHDAccountHS removeObject:outAddress];
//            }
            if (out.hdAccountId > 0) {
                [needNotifyHDAccountIdHS removeObject:@(out.hdAccountId)];
                if (out.hdAccountId == monitoredId) [missingMonitored removeIndex:out.outSn];
            }
        }
        // Older history pages can contain only some outputs of the same account.
        if (missingMonitored.count) [needNotifyHDAccountIdHS addObject:@(monitoredId)];
        isRegister = YES;
    } else {
        NSArray *inAddresses = [[BTTxProvider instance] getInAddresses:tx];
        NSArray *accountIds = inAddresses ? [[BTHDAccountAddressProvider instance] getRelatedHDAccountIdListFromAddresses:inAddresses] : nil;
        if (!accountIds) {
            if (writeFailed) *writeFailed = YES;
            return NO;
        }
        for (NSString *address in inAddresses) {
            if ([self.addressesSet containsObject:address]) {
                [needNotifyAddressHashSet addObject:address];
            }

//            if ([relatedAddressesHS containsObject:address]) {
//                [needNotifyHDAccountHS addObject:address];
//            }

        }
        [needNotifyHDAccountIdHS addObjectsFromArray:accountIds];
        isRegister = needNotifyAddressHashSet.count > 0 || needNotifyHDAccountIdHS.count > 0;
    }
    if (needNotifyAddressHashSet.count > 0 || needNotifyHDAccountIdHS.count > 0) {
        if (![[BTTxProvider instance] saveTransaction:tx compressedAccountId:compressedAccountId
                                      missingOutputs:missingMonitored]) {
            if (writeFailed) *writeFailed = YES;
            return NO;
        }
        DDLogDebug(@"register tx %@", [NSString hexWithHash:tx.txHash]);
    }
    for (BTAddress *address in [BTAddressManager instance].allAddresses) {
        if ([needNotifyAddressHashSet containsObject:address.address]) {
            [address registerTx:tx withTxNotificationType:txNotificationType];
        }
    }

//    NSMutableArray *needNotifyHDAddressList = [NSMutableArray new];
//    for (BTHDAccountAddress *a in relatedAddresses) {
//        if ([needNotifyHDAccountHS containsObject:a.address]) {
//            [needNotifyHDAddressList addObject:a];
//        }
//    }

//    if (needNotifyHDAddressList.count > 0) {
//        [self.hdAccountHot onNewTx:compressedTx withRelatedAddresses:needNotifyHDAddressList andTxNotificationType:txNotificationType];
//    }
    BOOL notifiedMonitored = NO;
    for (NSNumber *hdAccountId in needNotifyHDAccountIdHS) {
        if ([self hasHDAccountHot] && [self.hdAccountHot getHDAccountId] == [hdAccountId intValue]) {
            [self.hdAccountHot onNewTx:tx andTxNotificationType:txNotificationType];
        }
        if (!notifiedMonitored && [self hasHDAccountMonitored] && self.hdAccountMonitored.getHDAccountId == hdAccountId.intValue) {
            [self.hdAccountMonitored onNewTx:tx andTxNotificationType:txNotificationType];
            notifiedMonitored = txNotificationType == txReceive;
        }
    }

    return isRegister;
}

- (NSArray *)outs; {
    NSMutableArray *result = [NSMutableArray new];
    for (BTOut *out in [[BTTxProvider instance] getOuts]) {
        if ([[BTAddressManager instance].addressesSet containsObject:out.outAddress]) {
            [result addObject:getOutPoint(out.txHash, out.outSn)];
        }
    }
    return result;
}

- (NSArray *)unSpentOuts {
    NSMutableArray *result = [NSMutableArray new];
    for (BTOut *outItem in [[BTTxProvider instance] getUnSpentOuts]) {
        [result addObject:getOutPoint(outItem.txHash, outItem.outSn)];
    }
    return result;
}

- (void)hdmAddressAdded:(BTHDMAddress *)address {
    [_addressesSet addObject:address.address];
}

- (void)setHdmKeychain:(BTHDMKeychain *)hdmKeychain {
    if (!hdmKeychain) {
        _hdmKeychain = nil;
        return;
    }
    _hdmKeychain = hdmKeychain;
    hdmKeychain.addressChangeDelegate = self;
    NSArray *addresses = hdmKeychain.addresses;
    for (BTHDMAddress *a in addresses) {
        [_addressesSet addObject:a.address];
    }
}

- (BOOL)hasHDMKeychain {
    if ([[BTSettings instance] getAppMode] == COLD) {
        return _hdmKeychain != nil;
    } else {
        return _hdmKeychain && _hdmKeychain.addresses.count > 0;
    }
}

- (BTHDMKeychain *)hdmKeychain {
    return _hdmKeychain;
}

- (BOOL)hasHDAccountHot {
    return _hdAccountHot != nil;
}

- (BTHDAccount *)hdAccountHot {
    return _hdAccountHot;
}

- (void)setHdAccountHot:(BTHDAccount *)hdAccountHot {
    _hdAccountHot = hdAccountHot;
    PathType pathType = [[NSUserDefaults standardUserDefaults] objectForKey: BTHDAccountIsSegwitAddressType] ? EXTERNAL_BIP49_PATH : EXTERNAL_ROOT_PATH;
    [[NSNotificationCenter defaultCenter] postNotificationName:kHDAccountPaymentAddressChangedNotification object:[_hdAccountHot addressForPath:pathType] userInfo:@{kHDAccountPaymentAddressChangedNotificationFirstAdding : @(YES)}];
}

- (BOOL)hasHDAccountMonitored {
    return _hdAccountMonitored != nil;
}

- (BTHDAccount *)hdAccountMonitored {
    return _hdAccountMonitored;
}

- (void)setHdAccountMonitored:(BTHDAccount *)hdAccountMonitored {
    _hdAccountMonitored = hdAccountMonitored;
    PathType pathType = [[NSUserDefaults standardUserDefaults] objectForKey: BTHDAccountIsSegwitAddressType] ? EXTERNAL_BIP49_PATH : EXTERNAL_ROOT_PATH;
    [[NSNotificationCenter defaultCenter] postNotificationName:kHDAccountPaymentAddressChangedNotification object:[_hdAccountMonitored addressForPath:pathType] userInfo:@{kHDAccountPaymentAddressChangedNotificationFirstAdding : @(YES)}];
}

- (BOOL)hasHDAccountCold {
    if ([BTSettings instance].getAppMode == COLD) {
        NSArray *seeds = [[BTHDAccountProvider instance] getHDAccountSeeds];
        for (NSNumber *seedId in seeds) {
            if ([[BTHDAccountProvider instance] hasMnemonicSeed:seedId.intValue]) {
                return YES;
            }
        }
    }
    return NO;
}

- (BTHDAccountCold *)hdAccountCold {
    if ([BTSettings instance].getAppMode == COLD) {
        NSArray *seeds = [[BTHDAccountProvider instance] getHDAccountSeeds];
        for (NSNumber *seedId in seeds) {
            if ([[BTHDAccountProvider instance] hasMnemonicSeed:seedId.intValue]) {
                return [[BTHDAccountCold alloc] initWithSeedId:seedId.intValue];
            }
        }
    }
    return nil;
}

- (void)blockChainChanged; {
    for (BTAddress *address in self.allAddresses) {
        [address updateCache];
    }
}

- (void)mergeHistoryOutputs:(BTTx *)tx existing:(BTTx *)existing keepingAddresses:(NSSet *)addresses {
    if (!addresses && !existing) return;
    NSMutableArray *kept = addresses ? [NSMutableArray array] : nil;
    BTHDAccount *monitored = addresses.count && self.isReady && existing.source == 0 ? self.hdAccountMonitored : nil;
    NSInteger monitoredId = monitored.getHDAccountId;
    BOOL hasPageOutput = NO;
    if (monitoredId > 0) {
        for (BTOut *out in tx.outs) {
            if (out.outAddress && [addresses containsObject:out.outAddress]) {
                hasPageOutput = YES;
                break;
            }
        }
    }

    // Compressed pages can contain different subsets. Only the original output number is stable.
    NSMutableDictionary<NSNumber *, BTOut *> *byIndex = nil;
    if (existing) {
        byIndex = [NSMutableDictionary dictionaryWithCapacity:existing.outs.count];
        for (BTOut *out in existing.outs) byIndex[@(out.outSn)] = out;
    }
    for (BTOut *out in tx.outs) {
        BOOL requested = !addresses || (out.outAddress && [addresses containsObject:out.outAddress]);
        if (out.outStatus == reloadSpent) {
            BTOut *stored = byIndex[@(out.outSn)];
            // A spent output may be absent from the remaining UTXO addresses.
            // Only an explicit spend can override a peer receipt or cross that boundary.
            BOOL reported = hasPageOutput && out.hdAccountId == monitoredId && out.hasExplicitSpend &&
                    (!stored || ([out.outAddress isEqualToString:stored.outAddress] &&
                     (stored.hdAccountId <= 0 || stored.hdAccountId == monitoredId) &&
                     (stored.outStatus == unspent || stored.outStatus == reloadUnspent)));
            out.monitoredSpendOwner = reported ? monitored : nil;
            out.supplementalSpend = reported && !requested;
            if (reported) {
                requested = YES;
            } else if (stored) {
                out.outStatus = stored.outStatus;
            }
        }
        if (requested) [kept addObject:out];
    }
    if (kept) tx.outs = kept;
}

- (NSArray *)compressTxsForApi:(NSArray *)txList andAddress:(NSString *)address {
    return [self compressTxsForApi:txList andAddressArr:address ? @[address] : @[]];
}

- (NSArray *)compressTxsForApi:(NSArray *)txList andAddressArr:(NSArray *)addressArr {
    NSSet *addresses = [NSSet setWithArray:addressArr ?: @[]];
    NSMutableDictionary *txDict = [NSMutableDictionary new];
    for (BTTx *tx in txList) {
        txDict[tx.txHash] = tx;
        [[BTHDAccountAddressProvider instance] updateOutHDAccountId:tx];
    }
    NSMutableArray *txArr = [NSMutableArray array];
    BTTxProvider *txProvider = [BTTxProvider instance];
    for (BTTx *tx in txList) {
        BOOL compressed = tx.outs.count > COMPRESS_OUT_NUM && ![self isSendFromMe:tx andTxHashDict:txDict andAddressArr:addressArr];
        [self mergeHistoryOutputs:tx existing:[txProvider getTxDetailByTxHash:tx.txHash]
                keepingAddresses:compressed ? addresses : nil];
        [txArr addObject:tx];
    }
    return txArr;
}

- (BOOL)isSendFromMe:(BTTx *)tx andTxHashDict:(NSDictionary *)txDict andAddressArr:(NSArray *)addressArr {
    for (BTIn *btIn in tx.ins) {
        if (txDict[btIn.prevTxHash] != nil) {
            BTTx *prevTx = txDict[btIn.prevTxHash];
            for (BTOut *out in prevTx.outs) {
                if (out.outSn == btIn.prevOutSn) {
                    if ([addressArr containsObject:out.outAddress]) {
                        return YES;
                    }
                }
            }
        }
    }
    return NO;
}

- (NSMutableIndexSet *)compressReceipt:(BTTx *)tx monitoredAccountId:(NSInteger)monitoredId {
    NSMutableIndexSet *monitoredOutputs = nil;
    if (![self isSendFromMe:tx] && (!self.hasHDAccountHot || ![self.hdAccountHot isSendFromMe:tx]) && tx.outs.count > COMPRESS_OUT_NUM) {
        NSMutableArray *outList = [NSMutableArray new];
        NSMutableArray *hdAddresses = [NSMutableArray new];
        if (self.hasHDAccountHot) {
            [hdAddresses addObjectsFromArray:[self.hdAccountHot getBelongAccountAddressesFromAddresses:tx.getOutAddressList].allObjects];
        }
        for (BTOut *out in tx.outs) {
            NSString *outAddress = out.outAddress;
            if (monitoredId > 0 && out.hdAccountId == monitoredId) {
                if (!monitoredOutputs) monitoredOutputs = [NSMutableIndexSet indexSet];
                [monitoredOutputs addIndex:out.outSn];
                [outList addObject:out];
            } else if ([self.addressesSet containsObject:outAddress] || [hdAddresses containsObject:outAddress]) {
                [outList addObject:out];
            }
        }
        tx.outs = outList;
    }
    return monitoredOutputs;
}

- (BOOL)isSendFromMe:(BTTx *)tx; {
    NSArray *fromAddresses = [tx getInAddresses];
    return [self.addressesSet intersectsSet:[NSSet setWithArray:fromAddresses]];
}

- (BTHDAccount *)getHDAccountByHDAccountId:(int)hdAccountId; {
    if (self.hasHDAccountHot && self.hdAccountHot.getHDAccountId == hdAccountId) {
        return self.hdAccountHot;
    } else if (self.hasHDAccountMonitored && self.hdAccountMonitored.getHDAccountId == hdAccountId) {
        return self.hdAccountMonitored;
    } else {
        return nil;
    }
}

#pragma mark - for old version

+ (BOOL)updateKeyStoreFromFileToDbWithPasswordSeed:(BTPasswordSeed *)passwordSeed; {
    NSMutableArray *addresses = [NSMutableArray new];
    [addresses addObjectsFromArray:[BTAddressManager getPrivKeyAddressFromFile]];
    [addresses addObjectsFromArray:[BTAddressManager getTrashAddressFromFile]];
    [addresses addObjectsFromArray:[BTAddressManager getWatchOnlyAddressFromFile]];
    for (BTAddress *address in addresses) {
        [address setIsSyncComplete:NO];
    }
    BOOL result = [[BTAddressProvider instance] addAddresses:addresses andPasswordSeed:passwordSeed];
    for (int i = addresses.count - 1; i >= 0; i--) {
        BTAddress *address = addresses[i];
        if (address.hasPrivKey) {
            if (address.isTrashed) {
                [[BTAddressManager instance].trashAddresses insertObject:address atIndex:0];
            } else {
                [[BTAddressManager instance].privKeyAddresses insertObject:address atIndex:0];
                [[BTAddressManager instance].addressesSet addObject:address.address];
            }
        } else {
            [[BTAddressManager instance].watchOnlyAddresses insertObject:address atIndex:0];
            [[BTAddressManager instance].addressesSet addObject:address.address];
        }
    }
    return result;
}

+ (NSArray *)getPrivKeyAddressFromFile; {
    BOOL isSort = NO;
    NSMutableArray *privKeyAddresses = [NSMutableArray new];
    for (NSString *str in [BTUtils filesByModDate:[BTUtils getPrivDir]]) {
        NSInteger length = str.length;
        if ([str rangeOfString:@".pub"].length > 0) {
            NSString *note = [BTUtils readFile:[[BTUtils getPrivDir] stringByAppendingPathComponent:str]];
            NSArray *array = [note componentsSeparatedByString:@":"];
            long long sortTime = 0;
            BOOL isFromXRandom = NO;
            if (array.count > 3) {
                sortTime = [array[2] longLongValue];
                if (sortTime > 0) {
                    isSort = YES;
                }
                isFromXRandom = [BTUtils compareString:XRANDOM_FLAG compare:array[3]];

            }
            NSString *addressStr = [str substringToIndex:(NSUInteger) (length - 4)];
            NSString *privateKeyFullFileName = [NSString stringWithFormat:PRIVATE_KEY_FILE_NAME, [BTUtils getPrivDir], addressStr];
            NSString *encryptString = [BTUtils readFile:privateKeyFullFileName];
            BTAddress *btAddress = [[BTAddress alloc] initWithAddress:addressStr encryptPrivKey:encryptString pubKey:[array[0] hexToData] hasPrivKey:YES isSyncComplete:NO isXRandom:isFromXRandom addMode:Other];
            [btAddress setIsSyncComplete:[array[1] integerValue] == 1];
            [btAddress setSortTime:sortTime];
            [privKeyAddresses addObject:btAddress];
        }
    }
    if (isSort) {
        [privKeyAddresses sortUsingComparator:^NSComparisonResult(id obj1, id obj2) {
            if ([obj1 sortTime] > [obj2 sortTime]) return NSOrderedAscending;
            if ([obj1 sortTime] < [obj2 sortTime]) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    return privKeyAddresses;
}

+ (NSArray *)getWatchOnlyAddressFromFile; {
    BOOL isSort = NO;
    NSMutableArray *watchOnlyAddresses = [NSMutableArray new];
    for (NSString *str in [BTUtils filesByModDate:[BTUtils getWatchOnlyDir]]) {
        NSInteger length = str.length;
        if ([str rangeOfString:@".pub"].length > 0) {
            NSString *note = [BTUtils readFile:[[BTUtils getWatchOnlyDir] stringByAppendingPathComponent:str]];
            NSArray *array = [note componentsSeparatedByString:@":"];
            long long sortTime = 0;
            BOOL isFromXrandm = NO;
            if (array.count > 3) {
                sortTime = [array[2] longLongValue];
                if (sortTime > 0) {
                    isSort = YES;
                }
                isFromXrandm = [BTUtils compareString:XRANDOM_FLAG compare:array[3]];

            }
            BTAddress *btAddress = [[BTAddress alloc] initWithAddress:[str substringToIndex:(NSUInteger) (length - 4)] encryptPrivKey:nil pubKey:[array[0] hexToData] hasPrivKey:NO isSyncComplete:NO isXRandom:isFromXrandm addMode:Other];
            [btAddress setIsSyncComplete:[array[1] integerValue] == 1];
            [btAddress setSortTime:sortTime];
            [watchOnlyAddresses addObject:btAddress];
        }
    }
    if (isSort) {
        [watchOnlyAddresses sortUsingComparator:^NSComparisonResult(id obj1, id obj2) {
            if ([obj1 sortTime] > [obj2 sortTime]) return NSOrderedAscending;
            if ([obj1 sortTime] < [obj2 sortTime]) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    return watchOnlyAddresses;
}

+ (NSArray *)getTrashAddressFromFile; {
    BOOL isSort = NO;
    NSMutableArray *trashAddresses = [NSMutableArray new];
    for (NSString *str in [BTUtils filesByModDate:[BTUtils getTrashDir]]) {
        NSInteger length = str.length;
        if ([str rangeOfString:@".pub"].length > 0) {
            NSString *note = [BTUtils readFile:[[BTUtils getTrashDir] stringByAppendingPathComponent:str]];
            NSArray *array = [note componentsSeparatedByString:@":"];
            long long sortTime = 0;
            BOOL isFromXRandom = NO;
            if (array.count > 3) {
                sortTime = [array[2] longLongValue];
                if (sortTime > 0) {
                    isSort = YES;
                }
                isFromXRandom = [BTUtils compareString:XRANDOM_FLAG compare:array[3]];

            }

            NSString *addressStr = [str substringToIndex:(NSUInteger) (length - 4)];
            NSString *privateKeyFullFileName = [NSString stringWithFormat:PRIVATE_KEY_FILE_NAME, [BTUtils getTrashDir], addressStr];
            NSString *encryptString = [BTUtils readFile:privateKeyFullFileName];
            BTAddress *btAddress = [[BTAddress alloc] initWithAddress:addressStr encryptPrivKey:encryptString pubKey:[array[0] hexToData] hasPrivKey:YES isSyncComplete:NO isXRandom:isFromXRandom addMode:Other];
            [btAddress setIsSyncComplete:[array[1] integerValue] == 1];
            [btAddress setSortTime:sortTime];
            btAddress.isTrashed = YES;
            [trashAddresses addObject:btAddress];
        }
    }
    if (isSort) {
        [trashAddresses sortUsingComparator:^NSComparisonResult(id obj1, id obj2) {
            if ([obj1 sortTime] > [obj2 sortTime]) return NSOrderedAscending;
            if ([obj1 sortTime] < [obj2 sortTime]) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    return trashAddresses;
}
@end
