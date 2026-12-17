//
//  BTTxBuilder.m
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
//  limitations under the License.#import "BTTxBuilder.h"


#import "BTTx.h"
#import "BTTxBuilder.h"
#import "BTBlockChain.h"
#import "BTSettings.h"
#import "BTTxProvider.h"
#import "BTScriptBuilder.h"
#import "BTAddress.h"
#import "BTMinerFeeUtil.h"

static uint64_t minimumOutputForCoin(Coin coin) {
    return coin == BTC ? TX_MIN_OUTPUT_AMOUNT : TX_LEGACY_MIN_OUTPUT_AMOUNT;
}

static uint64_t finalMinerFeeForCoin(uint64_t fee, BOOL isNoPrivKey, Coin coin) {
    if (coin != BTC) fee = MAX(fee, 1000llu);
    return [BTMinerFeeUtil getFinalMinerFee:fee isNoPrivKey:isNoPrivKey];
}

@interface BTTxBuilderDefault ()
@property(nonatomic) BOOL insufficientFee;
@end

@implementation BTTxBuilder {
    BTTxBuilderEmptyWallet *emptyWallet;
}

+ (instancetype)instance; {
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

    emptyWallet = [BTTxBuilderEmptyWallet new];
    return self;
}

- (NSArray *)buildSplitCoinTxsWithOutputs:(NSArray *)unspendOuts toAddresses:(NSArray *)addresses amounts:(NSArray *)amounts changeAddress:(NSString *)changeAddress andError:(NSError **)error coin:(Coin)coin {
    uint64_t value = 0;
    for (NSNumber *amount in amounts) {
        value += [amount unsignedLongLongValue];
    }
    
    if (value > [BTTxBuilder getAmount:unspendOuts]) {
        *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_NOT_ENOUGH_MONEY_CODE
                                 userInfo:@{ERR_TX_NOT_ENOUGH_MONEY_LACK : @(value - [BTTxBuilder getAmount:unspendOuts])}];
        return nil;
    }
    
    NSArray *emptyWalletTxs = [self getEmptyWalletTxsWithOutputs:unspendOuts toAddresses:addresses changeAddress:changeAddress splitNumber:1 coin:coin];
    if (emptyWalletTxs != nil && emptyWalletTxs.count > 0) {
        return emptyWalletTxs;
    }
    
    *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_CAN_NOT_CALCULATE_CODE userInfo:nil];
    return nil;
}

- (NSArray *)getEmptyWalletTxsWithOutputs:(NSArray *)unspendOuts toAddresses:(NSArray *)addresses changeAddress:(NSString *)changeAddress splitNumber:(NSInteger)splitNumber coin:(Coin)coin {
    NSMutableArray *emptyWalletTxs = [NSMutableArray new];
    NSUInteger count = (unspendOuts.count % splitNumber == (splitNumber - 1) && splitNumber != 1) ? (unspendOuts.count / splitNumber + 1) : unspendOuts.count / splitNumber;
    for (int i = 0; i < splitNumber; i++) {
        NSArray *outs = [unspendOuts subarrayWithRange:NSMakeRange(i * count, MIN(count, unspendOuts.count - i * count))];
        NSArray *amounts = @[@([BTTxBuilder getAmount:outs])];
        BTTx *emptyWalletTx = [emptyWallet buildTxWithOutputs:outs toAddresses:addresses amounts:amounts changeAddress:changeAddress dynamicFeeBase:0 isNoPrivKey:true andTx:[BTTxBuilder prepareTxWithAmounts:amounts andAddresses:addresses] coin:coin];
        if (emptyWalletTx != nil && [BTTxBuilder estimationTxSizeWithSelectUnspentOuts:outs andOutCount:emptyWalletTx.outs.count] <= TX_MAX_SIZE) {
            emptyWalletTx.coin = coin;
            [emptyWalletTxs addObject:emptyWalletTx];
        } else if (emptyWalletTx != nil) {
            if (outs.count == 1) {
                return nil;
            }
            return [self getEmptyWalletTxsWithOutputs:unspendOuts toAddresses:addresses changeAddress:changeAddress splitNumber:splitNumber + 1 coin:coin];
        }
    }
    return emptyWalletTxs;
}

- (BTTx *)buildTxWithOutputs:(NSArray *)unspendOuts toAddresses:(NSArray *)addresses amounts:(NSArray *)amounts changeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andError:(NSError **)error {
    return [self buildTxWithOutputs:unspendOuts toAddresses:addresses amounts:amounts changeAddress:changeAddress
                   dynamicFeeBase:dynamicFeeBase isNoPrivKey:isNoPrivKey andError:error coin:BTC];
}

- (BTTx *)buildTxWithOutputs:(NSArray *)unspendOuts toAddresses:(NSArray *)addresses amounts:(NSArray *)amounts changeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andError:(NSError **)error coin:(Coin)coin {
    uint64_t value = 0;
    for (NSNumber *amount in amounts) {
        value += [amount unsignedLongLongValue];
    }

    uint64_t balance = [BTTxBuilder getAmount:unspendOuts];
    if (value > balance) {
        if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_NOT_ENOUGH_MONEY_CODE
                                 userInfo:@{ERR_TX_NOT_ENOUGH_MONEY_LACK : @(value - balance)}];
        return nil;
    }

    // HD payments use the requested rate or the wallet default. Split transactions use their own rates.
    uint64_t feeBase = dynamicFeeBase ?: [BTSettings instance].feeBase;
    BTTx *emptyWalletTx = nil;
    if (value == balance) {
        BTTx *sweep = [BTTxBuilder prepareTxWithAmounts:amounts andAddresses:addresses];
        if (sweep) {
            emptyWalletTx = [emptyWallet buildTxWithOutputs:unspendOuts toAddresses:addresses amounts:amounts
                    changeAddress:changeAddress dynamicFeeBase:feeBase isNoPrivKey:isNoPrivKey andTx:sweep coin:coin];
        }
        if (coin == BTC && !emptyWalletTx) {
            if (error) *error = [BTTxBuilder failedSweepError:sweep];
            return nil;
        }
    }
    if (emptyWalletTx != nil && [BTTxBuilder estimationTxSizeWithSelectUnspentOuts:unspendOuts andOutCount:emptyWalletTx.outs.count] <= TX_MAX_SIZE) {
        if (coin == BTC && emptyWalletTx.hasDustOut) {
            if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_DUST_OUT_CODE userInfo:nil];
            return nil;
        }
        emptyWalletTx.coin = coin;
        return emptyWalletTx;
    } else if (emptyWalletTx != nil) {
        if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_MAX_SIZE_CODE userInfo:nil];
        return nil;
    }

    return [BTTxBuilder fixedPaymentWithAmounts:amounts addresses:addresses coin:coin error:error
            build:^BTTx *(BTTxBuilderDefault *builder, BTTx *payment) {
        return [builder buildTxWithOutputs:unspendOuts toAddresses:addresses amounts:amounts changeAddress:changeAddress
                dynamicFeeBase:feeBase isNoPrivKey:isNoPrivKey andTx:payment coin:coin];
    }];
}

- (BTTx *)buildTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey andAmount:(NSArray *)amounts
                 andAddress:(NSArray *)addresses dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andError:(NSError **)error {
    return [self buildTxForAddress:address andScriptPubKey:scriptPubKey andAmount:amounts andAddress:addresses andChangeAddress:address.address dynamicFeeBase:dynamicFeeBase isNoPrivKey:isNoPrivKey andError:error];
}

- (BTTx *)buildTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey andAmount:(NSArray *)amounts
                 andAddress:(NSArray *)addresses andChangeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andError:(NSError **)error {
    return [self buildTxForAddress:address andScriptPubKey:scriptPubKey andAmount:amounts
                        andAddress:addresses andChangeAddress:changeAddress dynamicFeeBase:dynamicFeeBase isNoPrivKey:isNoPrivKey andError:error coin:BTC];
}

- (BTTx *)buildTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey andAmount:(NSArray *)amounts
                 andAddress:(NSArray *)addresses andChangeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andError:(NSError **)error coin:(Coin)coin {
    uint64_t value = 0;
    for (NSNumber *amount in amounts) {
        value += [amount unsignedLongLongValue];
    }
    NSArray *unspendTxs;
    NSArray *unspendOuts;
    switch (coin) {
        case BTC:
            unspendTxs = [[BTTxProvider instance] getUnspendTxWithAddress:address.address];
            unspendOuts = [BTTxBuilder getUnspendOutsFromTxs:unspendTxs];
            break;
        default:
            unspendOuts = [[BTTxProvider instance] getPrevOutsWithAddress:address.address coin:coin];
            unspendTxs = [[BTTxProvider instance] getPrevUnspendTxsWithAddress:address.address outs:unspendOuts];
            break;
    }
    NSArray *canSpendOuts = [BTTxBuilder getCanSpendOutsFromUnspendTxs:unspendTxs];
    NSArray *canNotSpendOuts = [BTTxBuilder getCanNotSpendOutsFromUnspendTxs:unspendTxs];
    uint64_t balance = [BTTxBuilder getAmount:unspendOuts];
    if (value > balance) {
        if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_NOT_ENOUGH_MONEY_CODE
                                 userInfo:@{ERR_TX_NOT_ENOUGH_MONEY_LACK : @(value - balance)}];
        return nil;
    } else if (value > [BTTxBuilder getAmount:canSpendOuts]) {
        if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_WAIT_CONFIRM_CODE
                                 userInfo:@{ERR_TX_WAIT_CONFIRM_AMOUNT : @([BTTxBuilder getAmount:canNotSpendOuts])}];
        return nil;
    } else if (value == balance && [BTTxBuilder getAmount:canNotSpendOuts] != 0) {
        // there is some unconfirm tx, it will not empty wallet
        if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_WAIT_CONFIRM_CODE
                                 userInfo:@{ERR_TX_WAIT_CONFIRM_AMOUNT : @([BTTxBuilder getAmount:canNotSpendOuts])}];
        return nil;
    }

    BTTx *emptyWalletTx = nil;
    if (value == balance || coin != BTC) {
        BTTx *sweep = [BTTxBuilder prepareTxWithAmounts:amounts andAddresses:addresses];
        if (sweep) {
            emptyWalletTx = [emptyWallet buildTxForAddress:address andScriptPubKey:scriptPubKey WithUnspendTxs:unspendTxs
                    andTx:sweep andChangeAddress:changeAddress dynamicFeeBase:dynamicFeeBase isNoPrivKey:isNoPrivKey coin:coin];
        }
        if (coin == BTC && !emptyWalletTx) {
            if (error) *error = [BTTxBuilder failedSweepError:sweep];
            return nil;
        }
    }
    if (emptyWalletTx != nil && [BTTxBuilder estimationTxSizeWithInCount:emptyWalletTx.ins.count andScriptPubKey:scriptPubKey andOuts:emptyWalletTx.outs andIsCompressed:address.isCompressed] <= TX_MAX_SIZE) {
        if (coin == BTC && emptyWalletTx.hasDustOut) {
            if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_DUST_OUT_CODE userInfo:nil];
            return nil;
        }
        return emptyWalletTx;
    } else if (emptyWalletTx != nil) {
        if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_MAX_SIZE_CODE userInfo:nil];
        return nil;
    }

    return [BTTxBuilder fixedPaymentWithAmounts:amounts addresses:addresses coin:coin error:error
            build:^BTTx *(BTTxBuilderDefault *builder, BTTx *payment) {
        return [builder buildTxForAddress:address andScriptPubKey:scriptPubKey WithUnspendTxs:unspendTxs andTx:payment
                andChangeAddress:changeAddress dynamicFeeBase:dynamicFeeBase isNoPrivKey:isNoPrivKey coin:coin];
    }];
}

- (NSArray *)buildSplitCoinTxsForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey andAmount:(NSArray *)amounts andAddress:(NSArray *)addresses andChangeAddress:(NSString *)changeAddress andError:(NSError **)error coin:(Coin)coin {
    uint64_t value = 0;
    for (NSNumber *amount in amounts) {
        value += [amount unsignedLongLongValue];
    }
    NSArray *unspendOuts = [[BTTxProvider instance] getPrevOutsWithAddress:address.address coin:coin];
    NSArray *unspendTxs = [[BTTxProvider instance] getPrevUnspendTxsWithAddress:address.address outs:unspendOuts];
    NSArray *canSpendOuts = [BTTxBuilder getCanSpendOutsFromUnspendTxs:unspendTxs];
    NSArray *canNotSpendOuts = [BTTxBuilder getCanNotSpendOutsFromUnspendTxs:unspendTxs];
    if (value > [BTTxBuilder getAmount:unspendOuts]) {
        *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_NOT_ENOUGH_MONEY_CODE
                                 userInfo:@{ERR_TX_NOT_ENOUGH_MONEY_LACK : @(value - [BTTxBuilder getAmount:unspendOuts])}];
        return nil;
    } else if (value > [BTTxBuilder getAmount:canSpendOuts]) {
        *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_WAIT_CONFIRM_CODE
                                 userInfo:@{ERR_TX_WAIT_CONFIRM_AMOUNT : @([BTTxBuilder getAmount:canNotSpendOuts])}];
        return nil;
    } else if (value == [BTTxBuilder getAmount:unspendOuts] && [BTTxBuilder getAmount:canNotSpendOuts] != 0) {
        // there is some unconfirm tx, it will not empty wallet
        *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_WAIT_CONFIRM_CODE
                                 userInfo:@{ERR_TX_WAIT_CONFIRM_AMOUNT : @([BTTxBuilder getAmount:canNotSpendOuts])}];
        return nil;
    }
    
    NSArray *emptyWalletTxs = [self getEmptyWalletTxsWithAddress:address andScriptPubKey:scriptPubKey WithUnspendTxs:unspendTxs andAddress:addresses andChangeAddress:changeAddress splitNumber:1 coin:coin];
    if (emptyWalletTxs != nil && emptyWalletTxs.count > 0) {
        return emptyWalletTxs;
    }
    
    *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_CAN_NOT_CALCULATE_CODE userInfo:nil];
    return nil;
}

- (NSArray *)buildBccTxsForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey andAmount:(NSArray *)amounts andAddress:(NSArray *)addresses andChangeAddress:(NSString *)changeAddress andUnspentOuts:(NSArray *)unspendOuts andError:(NSError **)error {
    uint64_t value = 0;
    for (NSNumber *amount in amounts) {
        value += [amount unsignedLongLongValue];
    }
    
    NSArray *emptyWalletTxs = [self getEmptyWalletTxsWithAddress:address andScriptPubKey:scriptPubKey WithUnspendOuts:unspendOuts andAddress:addresses andChangeAddress:changeAddress splitNumber:1];
    if (emptyWalletTxs != nil && emptyWalletTxs.count > 0) {
        return emptyWalletTxs;
    }
    
    *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_CAN_NOT_CALCULATE_CODE userInfo:nil];
    return nil;
}

- (NSArray *)getEmptyWalletTxsWithAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey WithUnspendTxs:(NSArray *)unspendTxs andAddress:(NSArray *)addresses andChangeAddress:(NSString *)changeAddress splitNumber:(NSInteger)splitNumber coin:(Coin)coin {
    NSMutableArray *emptyWalletTxs = [NSMutableArray new];
    NSUInteger count = (unspendTxs.count % splitNumber == (splitNumber - 1) && splitNumber != 1) ? (unspendTxs.count / splitNumber + 1) : unspendTxs.count / splitNumber;
    for (int i = 0; i < splitNumber; i++) {
        NSArray *txs = [unspendTxs subarrayWithRange:NSMakeRange(i * count, MIN(count, unspendTxs.count - i * count))];
        NSArray *outs = [BTTxBuilder getUnspendOutsFromTxs:txs];
        NSArray *amounts = @[@([BTTxBuilder getAmount:outs])];
        BTTx *emptyWalletTx = [emptyWallet buildTxForAddress:address andScriptPubKey:scriptPubKey WithUnspendTxs:txs
                                                       andTx:[BTTxBuilder prepareTxWithAmounts:amounts andAddresses:addresses] andChangeAddress:changeAddress dynamicFeeBase:0 isNoPrivKey:true coin:coin];
        if (emptyWalletTx != nil && [BTTxBuilder estimationTxSizeWithInCount:emptyWalletTx.ins.count andScriptPubKey:scriptPubKey andOuts:emptyWalletTx.outs andIsCompressed:address.isCompressed] <= TX_MAX_SIZE) {
            emptyWalletTx.coin = coin;
            [emptyWalletTxs addObject:emptyWalletTx];
        } else if (emptyWalletTx != nil) {
            if (outs.count == 1) {
                return nil;
            }
            return [self getEmptyWalletTxsWithAddress:address andScriptPubKey:scriptPubKey WithUnspendTxs:unspendTxs andAddress:addresses andChangeAddress:changeAddress splitNumber:splitNumber + 1 coin:coin];
        }
    }
    return emptyWalletTxs;
}

- (NSArray *)getEmptyWalletTxsWithAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey WithUnspendOuts:(NSArray *)unspendOuts andAddress:(NSArray *)addresses andChangeAddress:(NSString *)changeAddress splitNumber:(NSInteger)splitNumber {
    NSMutableArray *emptyWalletTxs = [NSMutableArray new];
    NSUInteger count = (unspendOuts.count % splitNumber == (splitNumber - 1) && splitNumber != 1) ? (unspendOuts.count / splitNumber + 1) : unspendOuts.count / splitNumber;
    for (int i = 0; i < splitNumber; i++) {
        NSArray *outs = [unspendOuts subarrayWithRange:NSMakeRange(i * count, MIN(count, unspendOuts.count - i * count))];
        NSArray *amounts = @[@([BTTxBuilder getAmount:outs])];
        
        BTTx *emptyWalletTx = [emptyWallet buildBccTxForAddress:address andScriptPubKey:scriptPubKey WithUnspendOuts:unspendOuts andTx:[BTTxBuilder prepareTxWithAmounts:amounts andAddresses:addresses] andChangeAddress:changeAddress];
        
        if (emptyWalletTx != nil && [BTTxBuilder estimationTxSizeWithInCount:emptyWalletTx.ins.count andScriptPubKey:scriptPubKey andOuts:emptyWalletTx.outs andIsCompressed:address.isCompressed] <= TX_MAX_SIZE) {
            emptyWalletTx.coin = BCC;
            [emptyWalletTxs addObject:emptyWalletTx];
        } else if (emptyWalletTx != nil) {
            if (outs.count == 1) {
                return nil;
            }
            return [self getEmptyWalletTxsWithAddress:address andScriptPubKey:scriptPubKey WithUnspendOuts:unspendOuts andAddress:addresses andChangeAddress:changeAddress splitNumber:splitNumber + 1];
        }
    }
    return emptyWalletTxs;
}

+ (NSError *)failedSweepError:(BTTx *)sweep {
    NSInteger code = !sweep ? ERR_TX_CAN_NOT_CALCULATE_CODE :
            (sweep.hasDustOut ? ERR_TX_DUST_OUT_CODE : ERR_TX_INSUFFICIENT_FEE_CODE);
    return [NSError errorWithDomain:ERROR_DOMAIN code:code userInfo:nil];
}

+ (BTTx *)fixedPaymentWithAmounts:(NSArray *)amounts addresses:(NSArray *)addresses coin:(Coin)coin
                           error:(NSError **)error build:(BTTx *(^)(BTTxBuilderDefault *, BTTx *))build {
    for (NSNumber *amount in amounts) {
        if (amount.unsignedLongLongValue < minimumOutputForCoin(coin)) {
            if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_DUST_OUT_CODE userInfo:nil];
            return nil;
        }
    }

    BTTx *payment = [self prepareTxWithAmounts:amounts andAddresses:addresses];
    BTTxBuilderDefault *builder = [BTTxBuilderDefault new];
    BTTx *tx = payment ? build(builder, payment) : nil;
    if (tx && tx.estimationTxSize > 0 && tx.estimationTxSize <= TX_MAX_SIZE) {
        tx.coin = coin;
        return tx;
    }
    NSInteger code = tx ? ERR_TX_MAX_SIZE_CODE : ERR_TX_CAN_NOT_CALCULATE_CODE;
    if (coin == BTC && builder.insufficientFee) code = ERR_TX_INSUFFICIENT_FEE_CODE;
    if (error) *error = [NSError errorWithDomain:ERROR_DOMAIN code:code userInfo:nil];
    return nil;
}

+ (BTTx *)prepareTxWithAmounts:(NSArray *)amounts andAddresses:(NSArray *)addresses; {
    BTTx *tx = [BTTx new];
    for (NSUInteger i = 0; i < amounts.count; i++) {
//        NSMutableData *script = [NSMutableData data];
//        [script appendScriptPubKeyForAddress:addresses[i]];
        uint64_t amount = [amounts[i] unsignedLongLongValue];
        [tx addOutputAddress:addresses[i] amount:amount];
//        [tx addOutputScript:script amount:amount];
    }
    BOOL isOutScriptValid = YES;
    for (BTOut *out in tx.outs) {
        isOutScriptValid &= out.outScript.length > 0;
    }
    if (isOutScriptValid) {
        return tx;
    } else {
        return nil;
    }
}

+ (size_t)estimationTxSizeWithSelectUnspentOuts:(NSArray *)selectUnspentOuts andOutCount:(NSUInteger)outCount {
    uint size = 10;
    uint p2shCount = 0;
    for (BTOut *out in selectUnspentOuts) {
        size += 149;
        if ([[[BTScript alloc] initWithProgram:out.outScript] isSentToP2SH]) {
            size += 24;
            p2shCount += 1;
        }
    }
    size += 34 * outCount;
    if (p2shCount > 0) {
        uint baseTxSize = size - (SIG_SIZE + 33) * p2shCount;
        uint weight = baseTxSize * 3 + size;
        return round((float) weight / 4.0);
    } else {
        return size;
    }
}

+ (size_t)estimationTxSizeWithInCount:(NSUInteger)inCount andScriptPubKey:(NSData *)scriptPubKeyData andOuts:(NSArray *)outs andIsCompressed:(BOOL)isCompressed; {
    uint size = 8 + [NSMutableData sizeOfVarInt:inCount] + [NSMutableData sizeOfVarInt:outs.count];

    BTScript *scriptPubKey = [[BTScript alloc] initWithProgram:scriptPubKeyData];
    BTScript *redeemScript = nil;
    if ([scriptPubKey isMultiSigRedeem]) {
        redeemScript = scriptPubKey;
        scriptPubKey = [BTScriptBuilder createP2SHOutputScriptWithMultiSigRedeem:redeemScript];
    }
    uint sigScriptSize = [scriptPubKey getSizeRequiredToSpendWithRedeemScript:redeemScript andIsCompressed:isCompressed];
    size += inCount * (32 + 4 + [NSMutableData sizeOfVarInt:sigScriptSize] + sigScriptSize + 4);

    for (BTOut *out in outs) {
        size += 8 + [NSMutableData sizeOfVarInt:out.outScript.length] + out.outScript.length;
    }
    return size;
}

+ (BOOL)needMinFee:(BTTx *)tx; {
    // note: for now must require fee because zero fee maybe cause the tx confirmed in long time
    return YES;
//    for (NSNumber *amount in amounts) {
//        if ([[BTSettings instance] ensureMinRequiredFee] && [amount unsignedLongLongValue] < CENT) {
//            return YES;
//        }
//    }
//    return NO;
}

+ (uint64_t)getAmount:(NSArray *)outs; {
    uint64_t amount = 0;
    for (BTOut *outItem in outs) {
        amount += outItem.outValue;
    }
    return amount;
}

+ (uint64_t)getCoinDepth:(NSArray *)outs; {
    uint64_t coinDepth = 0;
    for (BTOut *outItem in outs) {
        coinDepth += [BTBlockChain instance].lastBlock.blockNo * outItem.outValue - outItem.coinDepth + outItem.outValue;
    }
    return coinDepth;
}

+ (NSArray *)getUnspendOutsFromTxs:(NSArray *)txs; {
    NSMutableArray *result = [NSMutableArray new];
    for (BTTx *txItem in txs) {
        [result addObject:txItem.outs[0]];
    }
    return result;
}

+ (NSArray *)getCanSpendOutsFromUnspendTxs:(NSArray *)txs; {
    NSMutableArray *result = [NSMutableArray new];
    for (BTTx *txItem in txs) {
        if (txItem.blockNo != TX_UNCONFIRMED || txItem.source > 0) {
            [result addObject:txItem.outs[0]];
        }
    }
    return result;
}

+ (NSArray *)getCanNotSpendOutsFromUnspendTxs:(NSArray *)txs; {
    NSMutableArray *result = [NSMutableArray new];
    for (BTTx *txItem in txs) {
        if (txItem.blockNo == TX_UNCONFIRMED && txItem.source == 0) {
            [result addObject:txItem.outs[0]];
        }
    }
    return result;
}

@end

NSComparator const unspentOutComparator = ^NSComparisonResult(id obj1, id obj2) {
    BTOut *outItem1 = (BTOut *) obj1;
    BTOut *outItem2 = (BTOut *) obj2;
    uint64_t coinDepth1 = [BTBlockChain instance].lastBlock.blockNo * outItem1.outValue - outItem1.coinDepth + outItem1.outValue;
    uint64_t coinDepth2 = [BTBlockChain instance].lastBlock.blockNo * outItem2.outValue - outItem2.coinDepth + outItem2.outValue;
    if (coinDepth1 > coinDepth2) return NSOrderedAscending;
    if (coinDepth1 < coinDepth2) return NSOrderedDescending;
    if ([outItem1 outValue] > [outItem2 outValue]) return NSOrderedAscending;
    if ([outItem1 outValue] < [outItem2 outValue]) return NSOrderedDescending;
    uint8_t *bytes1 = (uint8_t *) [outItem1.txHash bytes];
    uint8_t *bytes2 = (uint8_t *) [outItem2.txHash bytes];

    for (NSUInteger i = 0; i < MIN([outItem1.txHash length], [outItem2.txHash length]); ++i) {
        if (bytes1[i] != bytes2[i]) {
            if (bytes1[i] > bytes2[i]) return NSOrderedDescending;
            if (bytes1[i] < bytes2[i]) return NSOrderedAscending;
        }
    }

    if ([outItem1 outSn] > [outItem2 outSn]) return NSOrderedDescending;
    if ([outItem1 outSn] < [outItem2 outSn]) return NSOrderedAscending;

    return NSOrderedSame;
};

static const int changeOutputSize = 34;

// Only keep a no-change alternative when adding the output itself makes the fee unaffordable.
static BOOL canOnlyFundWithoutChange(int size, uint64_t feeBase, uint64_t availableFee, BOOL isNoPrivKey) {
    if (availableFee >= round(size * feeBase / 1000.0)) return NO;
    uint64_t fee = round((size - changeOutputSize) * feeBase / 1000.0);
    return availableFee >= [BTMinerFeeUtil getFinalMinerFee:fee isNoPrivKey:isNoPrivKey];
}

@implementation BTTxBuilderDefault {

}
- (BTTx *)buildTxWithOutputs:(NSArray *)unspendouts toAddresses:(NSArray *)addresses amounts:(NSArray *)amounts changeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andTx:(BTTx *)tx coin:(Coin)coin {
    self.insufficientFee = NO;
    BOOL ensureMinRequiredFee = [[BTSettings instance] ensureMinRequiredFee];
    uint64_t feeBase = dynamicFeeBase ?: [BTSettings instance].feeBase;
    
    NSMutableArray *outs = [NSMutableArray arrayWithArray:unspendouts];
    [outs sortUsingComparator:unspentOutComparator];

    uint64_t additionalValueForNextCategory = 0;
    NSArray *selection3 = nil;
    NSArray *selection2 = nil;
    BTOut *selection2Change = nil;
    NSArray *selection1 = nil;
    BTOut *selection1Change = nil;

    int lastCalculatedSize = 0;
    uint64_t valueNeeded;
    uint64_t value = 0;
    for (BTOut *out in tx.outs) {
        value += out.outValue;
    }

    BOOL needAtLeastReferenceFee = [BTTxBuilder needMinFee:tx];

    NSArray *bestCoinSelection = nil;
    BTOut *bestChangeOutput = nil;
    while (YES) {
        uint64_t fees = 0;

        if (lastCalculatedSize > 0) {
            // If the size is exactly 1000 bytes then we'll over-pay, but this should be rare.
            fees += round(lastCalculatedSize * feeBase / 1000.0);
        }
        
        fees = finalMinerFeeForCoin(fees, isNoPrivKey, coin);

        valueNeeded = value + fees;

        if (additionalValueForNextCategory > 0)
            valueNeeded += additionalValueForNextCategory;

        uint64_t additionalValueSelected = additionalValueForNextCategory;

        NSArray *selectedOuts = [self selectOuts:outs forAmount:valueNeeded];

        if ([BTTxBuilder getAmount:selectedOuts] < valueNeeded)
            break;

        // no fee logic
        if (!needAtLeastReferenceFee) {
            uint64_t total = [BTTxBuilder getAmount:selectedOuts];
            if (total - value < CENT && total - value >= feeBase) {
                needAtLeastReferenceFee = YES;
                continue;
            }
            size_t s = [BTTxBuilder estimationTxSizeWithSelectUnspentOuts:selectedOuts andOutCount:tx.outs.count];
            if (total - value > CENT)
                s += 34;
            if (!([BTTxBuilder getCoinDepth:selectedOuts] > TX_FREE_MIN_PRIORITY * s)) {
                needAtLeastReferenceFee = YES;
                continue;
            }
        }

        BOOL eitherCategory2Or3 = NO;
        BOOL isCategory3 = NO;

        uint64_t change = [BTTxBuilder getAmount:selectedOuts] - valueNeeded;
        if (additionalValueSelected > 0)
            change += additionalValueSelected;

        int size = 0;
        BTOut *changeOutput = nil;
        if (change > 0) {
            changeOutput = [BTOut new];
            changeOutput.outValue = change;
            changeOutput.outAddress = changeAddress;
            // If the change output would result in this transaction being rejected as dust, just drop the change and make it a fee
            if (ensureMinRequiredFee && minimumOutputForCoin(coin) >= change) {
                // This solution definitely fits in category 3
                isCategory3 = true;
                additionalValueForNextCategory = feeBase + minimumOutputForCoin(coin) + 1;
            } else {
                // todo: calculate size
                size += changeOutputSize;
//                size += changeOutput.bitcoinSerialize().length + VarInt.sizeOf(req.tx.getOutputs().size()) - VarInt.sizeOf(req.tx.getOutputs().size() - 1);
                // This solution is either category 1 or 2
                if (!eitherCategory2Or3) // must be category 1
                    additionalValueForNextCategory = 0;
            }
        } else {
            if (eitherCategory2Or3) {
                // This solution definitely fits in category 3 (we threw away change because it was smaller than MIN_TX_FEE)
                isCategory3 = true;
                additionalValueForNextCategory = feeBase + 1;
            }
        }

        size += [BTTxBuilder estimationTxSizeWithSelectUnspentOuts:selectedOuts andOutCount:tx.outs.count];
        if (size > lastCalculatedSize && feeBase > 0) {
            if (coin == BTC && !selection3 && change > 0 && !isCategory3 &&
                    canOnlyFundWithoutChange(size, feeBase, fees + change, isNoPrivKey)) {
                // Compare this no-change fee with the cost of adding more inputs.
                selection3 = selectedOuts;
            }
            lastCalculatedSize = size;
            // We need more fees anyway, just try again with the same additional value
            additionalValueForNextCategory = additionalValueSelected;
            continue;
        }

        if (isCategory3) {
            if (selection3 == nil)
                selection3 = selectedOuts;
        } else if (eitherCategory2Or3) {
            // If we are in selection2, we will require at least CENT additional. If we do that, there is no way
            // we can end up back here because CENT additional will always get us to 1
            if (selection2 != nil) {
                uint64_t oldFee = [BTTxBuilder getAmount:selection2] - selection2Change.outValue - value;
                uint64_t newFee = [BTTxBuilder getAmount:selectedOuts] - changeOutput.outValue - value;
                if (newFee <= oldFee) {
                    selection2 = selectedOuts;
                    selection2Change = changeOutput;
                }
            } else {
                selection2 = selectedOuts;
                selection2Change = changeOutput;
            }
        } else {
            // Once we get a category 1 (change kept), we should break out of the loop because we can't do better
            if (selection1 != nil) {
                uint64_t oldFee = [BTTxBuilder getAmount:selection1] - value;
                if (selection1Change != nil) {
                    oldFee -= selection1Change.outValue;
                }
                uint64_t newFee = [BTTxBuilder getAmount:selectedOuts] - value;
                if (changeOutput != nil) {
                    newFee -= changeOutput.outValue;
                }
                if (newFee <= oldFee) {
                    selection1 = selectedOuts;
                    selection1Change = changeOutput;
                }
            } else {
                selection1 = selectedOuts;
                selection1Change = changeOutput;
            }
        }

        if (additionalValueForNextCategory > 0) {
            continue;
        }
        break;
    }

    if (selection3 == nil && selection2 == nil && selection1 == nil) {
        self.insufficientFee = YES;
        return nil;
    }

    uint64_t lowestFee = 0;

    if (selection1 != nil) {
        if (selection1Change != nil)
            lowestFee = [BTTxBuilder getAmount:selection1] - selection1Change.outValue - value;
        else
            lowestFee = [BTTxBuilder getAmount:selection1] - value;
        bestCoinSelection = selection1;
        bestChangeOutput = selection1Change;
    }

    if (selection2 != nil) {
        uint64_t fee = [BTTxBuilder getAmount:selection2] - selection2Change.outValue - value;
        if (lowestFee == 0 || fee < lowestFee) {
            lowestFee = fee;
            bestCoinSelection = selection2;
            bestChangeOutput = selection2Change;
        }
    }

    if (selection3 != nil) {
        if (lowestFee == 0 || [BTTxBuilder getAmount:selection3] - value < lowestFee) {
            bestCoinSelection = selection3;
            bestChangeOutput = nil;
        }
    }

    if (bestChangeOutput != nil) {
        if (!bestChangeOutput.outAddress.length) return nil;
        [tx addOutputAddress:bestChangeOutput.outAddress amount:bestChangeOutput.outValue];
        BTOut *change = tx.outs.lastObject;
        if (!change.outScript.length) return nil;
    }

    for (BTOut *outItem in bestCoinSelection) {
        [tx addInputHash:outItem.txHash index:outItem.outSn script:outItem.outScript];
    }

    tx.estimationTxSize = (uint)[BTTxBuilder estimationTxSizeWithSelectUnspentOuts:bestCoinSelection andOutCount:tx.outs.count];
    tx.source = 1;
    return tx;
}

- (BTTx *)buildTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey WithUnspendTxs:(NSArray *)unspendTxs andTx:(BTTx *)tx andChangeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey coin:(Coin)coin {
    self.insufficientFee = NO;
    BOOL ensureMinRequiredFee = [[BTSettings instance] ensureMinRequiredFee];
    uint64_t feeBase = [[BTSettings instance] feeBase];
    if (coin == BTC && dynamicFeeBase > 0) {
        feeBase = dynamicFeeBase;
    }
    
    NSMutableArray *outs = [NSMutableArray arrayWithArray:[BTTxBuilder getCanSpendOutsFromUnspendTxs:unspendTxs]];
    [outs sortUsingComparator:unspentOutComparator];

    uint64_t additionalValueForNextCategory = 0;
    NSArray *selection3 = nil;
    NSArray *selection2 = nil;
    BTOut *selection2Change = nil;
    NSArray *selection1 = nil;
    BTOut *selection1Change = nil;

    int lastCalculatedSize = 0;
    uint64_t valueNeeded;
    uint64_t value = 0;
    for (BTOut *out in tx.outs) {
        value += out.outValue;
    }

    BOOL needAtLeastReferenceFee = [BTTxBuilder needMinFee:tx];

    NSArray *bestCoinSelection = nil;
    BTOut *bestChangeOutput = nil;
    while (YES) {
        uint64_t fees = 0;

        if (lastCalculatedSize > 0) {
            // If the size is exactly 1000 bytes then we'll over-pay, but this should be rare.
            fees += round(lastCalculatedSize * feeBase / 1000.0);
        }

        fees = finalMinerFeeForCoin(fees, isNoPrivKey, coin);

        valueNeeded = value + fees;

        if (additionalValueForNextCategory > 0)
            valueNeeded += additionalValueForNextCategory;

        uint64_t additionalValueSelected = additionalValueForNextCategory;

        NSArray *selectedOuts = [self selectOuts:outs forAmount:valueNeeded];

        if ([BTTxBuilder getAmount:selectedOuts] < valueNeeded)
            break;

        // no fee logic
        if (!needAtLeastReferenceFee) {
            uint64_t total = [BTTxBuilder getAmount:selectedOuts];
            if (total - value < CENT && total - value >= feeBase) {
                needAtLeastReferenceFee = YES;
                continue;
            }
            size_t s = [BTTxBuilder estimationTxSizeWithInCount:selectedOuts.count andScriptPubKey:scriptPubKey andOuts:tx.outs andIsCompressed:address.isCompressed];
            if (total - value > CENT)
                s += 34;
            if (!([BTTxBuilder getCoinDepth:selectedOuts] > TX_FREE_MIN_PRIORITY * s)) {
                needAtLeastReferenceFee = YES;
                continue;
            }
        }

        BOOL eitherCategory2Or3 = NO;
        BOOL isCategory3 = NO;

        uint64_t change = [BTTxBuilder getAmount:selectedOuts] - valueNeeded;
        if (additionalValueSelected > 0)
            change += additionalValueSelected;

        int size = 0;
        BTOut *changeOutput = nil;
        if (change > 0) {
            changeOutput = [BTOut new];
            changeOutput.outValue = change;
            if (changeAddress && changeAddress.length > 0) {
                changeOutput.outAddress = changeAddress;
            } else {
                changeOutput.outAddress = address.address;
            }
            // If the change output would result in this transaction being rejected as dust, just drop the change and make it a fee
            if (ensureMinRequiredFee && minimumOutputForCoin(coin) >= change) {
                // This solution definitely fits in category 3
                isCategory3 = true;
                additionalValueForNextCategory = feeBase + minimumOutputForCoin(coin) + 1;
            } else {
                // todo: calculate size
                size += changeOutputSize;
//                size += changeOutput.bitcoinSerialize().length + VarInt.sizeOf(req.tx.getOutputs().size()) - VarInt.sizeOf(req.tx.getOutputs().size() - 1);
                // This solution is either category 1 or 2
                if (!eitherCategory2Or3) // must be category 1
                    additionalValueForNextCategory = 0;
            }
        } else {
            if (eitherCategory2Or3) {
                // This solution definitely fits in category 3 (we threw away change because it was smaller than MIN_TX_FEE)
                isCategory3 = true;
                additionalValueForNextCategory = feeBase + 1;
            }
        }

        size += [BTTxBuilder estimationTxSizeWithInCount:selectedOuts.count andScriptPubKey:scriptPubKey andOuts:tx.outs andIsCompressed:address.isCompressed];
        if (size > lastCalculatedSize && feeBase > 0) {
            if (coin == BTC && !selection3 && change > 0 && !isCategory3 &&
                    canOnlyFundWithoutChange(size, feeBase, fees + change, isNoPrivKey)) {
                // Compare this no-change fee with the cost of adding more inputs.
                selection3 = selectedOuts;
            }
            lastCalculatedSize = size;
            // We need more fees anyway, just try again with the same additional value
            additionalValueForNextCategory = additionalValueSelected;
            continue;
        }

        if (isCategory3) {
            if (selection3 == nil)
                selection3 = selectedOuts;
        } else if (eitherCategory2Or3) {
            // If we are in selection2, we will require at least CENT additional. If we do that, there is no way
            // we can end up back here because CENT additional will always get us to 1
            if (selection2 != nil) {
                uint64_t oldFee = [BTTxBuilder getAmount:selection2] - selection2Change.outValue - value;
                uint64_t newFee = [BTTxBuilder getAmount:selectedOuts] - changeOutput.outValue - value;
                if (newFee <= oldFee) {
                    selection2 = selectedOuts;
                    selection2Change = changeOutput;
                }
            } else {
                selection2 = selectedOuts;
                selection2Change = changeOutput;
            }
        } else {
            // Once we get a category 1 (change kept), we should break out of the loop because we can't do better
            if (selection1 != nil) {
                uint64_t oldFee = [BTTxBuilder getAmount:selection1] - value;
                if (selection1Change != nil) {
                    oldFee -= selection1Change.outValue;
                }
                uint64_t newFee = [BTTxBuilder getAmount:selectedOuts] - value;
                if (changeOutput != nil) {
                    newFee -= changeOutput.outValue;
                }
                if (newFee <= oldFee) {
                    selection1 = selectedOuts;
                    selection1Change = changeOutput;
                }
            } else {
                selection1 = selectedOuts;
                selection1Change = changeOutput;
            }
        }

        if (additionalValueForNextCategory > 0) {
            continue;
        }
        break;
    }

    if (selection3 == nil && selection2 == nil && selection1 == nil) {
        self.insufficientFee = YES;
        DDLogDebug(@"%@ did not calculate valid tx", address.address);
        return nil;
    }

    uint64_t lowestFee = 0;

    if (selection1 != nil) {
        if (selection1Change != nil)
            lowestFee = [BTTxBuilder getAmount:selection1] - selection1Change.outValue - value;
        else
            lowestFee = [BTTxBuilder getAmount:selection1] - value;
        bestCoinSelection = selection1;
        bestChangeOutput = selection1Change;
    }

    if (selection2 != nil) {
        uint64_t fee = [BTTxBuilder getAmount:selection2] - selection2Change.outValue - value;
        if (lowestFee == 0 || fee < lowestFee) {
            lowestFee = fee;
            bestCoinSelection = selection2;
            bestChangeOutput = selection2Change;
        }
    }

    if (selection3 != nil) {
        if (lowestFee == 0 || [BTTxBuilder getAmount:selection3] - value < lowestFee) {
            bestCoinSelection = selection3;
            bestChangeOutput = nil;
        }
    }

    if (bestChangeOutput != nil) {
        if (!bestChangeOutput.outAddress.length) return nil;
        [tx addOutputAddress:bestChangeOutput.outAddress amount:bestChangeOutput.outValue];
        BTOut *change = tx.outs.lastObject;
        if (!change.outScript.length) return nil;
    }

    for (BTOut *outItem in bestCoinSelection) {
        [tx addInputHash:outItem.txHash index:outItem.outSn script:scriptPubKey];
    }

    tx.estimationTxSize = (uint)[BTTxBuilder estimationTxSizeWithInCount:tx.ins.count andScriptPubKey:scriptPubKey
                                                                andOuts:tx.outs andIsCompressed:address.isCompressed];
    tx.source = 1;
    return tx;
}

- (NSArray *)selectOuts:(NSArray *)outs forAmount:(uint64_t)amount; {
    NSMutableArray *result = [NSMutableArray new];
    uint64_t sum = 0;
    for (BTOut *outItem in outs) {
        sum += outItem.outValue;
        [result addObject:outItem];
        if (sum >= amount) break;
    }
    return result;
}

@end

@implementation BTTxBuilderEmptyWallet {

}
- (BTTx *)buildTxWithOutputs:(NSArray *)outs toAddresses:(NSArray *)addresses amounts:(NSArray *)amounts changeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andTx:(BTTx *)tx coin:(Coin)coin {
    uint64_t feeBase = dynamicFeeBase ?: [BTTx getSplitNormalFeeForCoin:coin];
    
    uint64_t value = 0;
    for (BTOut *out in tx.outs) {
        value += out.outValue;
    }
    BOOL needMinFee = [BTTxBuilder needMinFee:tx];

    if (value != [BTTxBuilder getAmount:outs]) {
        return nil;
    }

    uint64_t fees = 0;
    if (needMinFee) {
        fees = feeBase;
    } else {
        // no fee logic
        size_t s = [BTTxBuilder estimationTxSizeWithSelectUnspentOuts:outs andOutCount:tx.outs.count];
        if (!([BTTxBuilder getCoinDepth:outs] > TX_FREE_MIN_PRIORITY * s)) {
            fees = feeBase;
        }
    }

    size_t size = [BTTxBuilder estimationTxSizeWithSelectUnspentOuts:outs andOutCount:tx.outs.count];
    fees = round(size * feeBase / 1000.0);

    if (coin == BTC || fees > 0) {
        fees = finalMinerFeeForCoin(fees, isNoPrivKey, coin);
        BTTx *newTx = [BTTx new];
        for (NSUInteger i = 0; i < tx.outs.count; i++) {
            BTOut *out = tx.outs[i];
            uint64_t amount = out.outValue;
            if (i == tx.outs.count - 1) {
                if (amount > fees) {
                    amount -= fees;
                } else {
                    return nil;
                }
            }
            [newTx addOutputAddress:out.outAddress amount:amount];
        }
        tx = newTx;
        [tx setEstimationTxSize:size];
    }
    for (BTOut *outItem in outs) {
        [tx addInputHash:outItem.txHash index:outItem.outSn script:outItem.outScript];
    }

    tx.source = 1;
    return tx;
}

- (BTTx *)buildTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey WithUnspendTxs:(NSArray *)unspendTxs andTx:(BTTx *)tx andChangeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey coin:(Coin)coin {
    uint64_t feeBase = [BTTx getSplitNormalFeeForCoin:coin];
    if (coin == BTC && dynamicFeeBase > 0) {
        feeBase = dynamicFeeBase;
    }
    
    NSMutableArray *outs = [NSMutableArray arrayWithArray:[BTTxBuilder getCanSpendOutsFromUnspendTxs:unspendTxs]];
    NSMutableArray *unspendOuts = [NSMutableArray arrayWithArray:[BTTxBuilder getUnspendOutsFromTxs:unspendTxs]];

    uint64_t value = 0;
    for (BTOut *out in tx.outs) {
        value += out.outValue;
    }
    BOOL needMinFee = [BTTxBuilder needMinFee:tx];

    if (value != [BTTxBuilder getAmount:unspendOuts] || value != [BTTxBuilder getAmount:outs]) {
        return nil;
    }

    uint64_t fees = 0;
    if (needMinFee) {
        fees = feeBase;
    } else {
        // no fee logic
        size_t s = [BTTxBuilder estimationTxSizeWithInCount:outs.count andScriptPubKey:scriptPubKey andOuts:tx.outs andIsCompressed:address.isCompressed];
        if (!([BTTxBuilder getCoinDepth:outs] > TX_FREE_MIN_PRIORITY * s)) {
            fees = feeBase;
        }
    }

    size_t size = [BTTxBuilder estimationTxSizeWithInCount:outs.count andScriptPubKey:scriptPubKey andOuts:tx.outs andIsCompressed:address.isCompressed];
    fees = round(size * feeBase / 1000.0);

    if (coin == BTC || fees > 0) {
        fees = finalMinerFeeForCoin(fees, isNoPrivKey, coin);
        BTTx *newTx = [BTTx new];
        for (NSUInteger i = 0; i < tx.outs.count; i++) {
            BTOut *out = tx.outs[i];
            uint64_t amount = out.outValue;
            if (i == tx.outs.count - 1) {
                if (amount > fees) {
                    amount -= fees;
                } else {
                    return nil;
                }
            }
            [newTx addOutputAddress:out.outAddress amount:amount];
        }
        tx = newTx;
        [tx setEstimationTxSize:size];
    }
    for (BTOut *outItem in outs) {
        [tx addInputHash:outItem.txHash index:outItem.outSn script:scriptPubKey];
    }

    tx.source = 1;
    return tx;
}

- (BTTx *)buildBccTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey WithUnspendOuts:(NSArray *)unspendOuts andTx:(BTTx *)tx andChangeAddress:(NSString *)changeAddress {
    uint64_t feeBase = [[BTSettings instance] feeBase];
    NSMutableArray *outs = [NSMutableArray arrayWithArray:unspendOuts];
    
    uint64_t value = 0;
    for (BTOut *out in tx.outs) {
        value += out.outValue;
    }
    BOOL needMinFee = [BTTxBuilder needMinFee:tx];
    
    if (value != [BTTxBuilder getAmount:unspendOuts] || value != [BTTxBuilder getAmount:outs]) {
        return nil;
    }
    
    uint64_t fees = 0;
    if (needMinFee) {
        fees = feeBase;
    } else {
        // no fee logic
        size_t s = [BTTxBuilder estimationTxSizeWithInCount:outs.count andScriptPubKey:scriptPubKey andOuts:tx.outs andIsCompressed:address.isCompressed];
        if (!([BTTxBuilder getCoinDepth:outs] > TX_FREE_MIN_PRIORITY * s)) {
            fees = feeBase;
        }
    }
    
    size_t size = [BTTxBuilder estimationTxSizeWithInCount:outs.count andScriptPubKey:scriptPubKey andOuts:tx.outs andIsCompressed:address.isCompressed];
    fees = round(size * feeBase / 1000.0);
    
    // note : like bitcoinj, empty wallet will not check min output
    if (fees > 0) {
        fees = finalMinerFeeForCoin(fees, address.hasPrivKey, BCC);
        BTTx *newTx = [BTTx new];
        for (NSUInteger i = 0; i < tx.outs.count; i++) {
            BTOut *out = tx.outs[i];
            uint64_t amount = out.outValue;
            if (i == tx.outs.count - 1) {
                if (amount > fees) {
                    amount -= fees;
                } else {
                    return nil;
                }
            }
            [newTx addOutputAddress:out.outAddress amount:amount];
        }
        tx = newTx;
    }
    for (BTOut *outItem in outs) {
        [tx addInputHash:outItem.txHash index:outItem.outSn script:scriptPubKey];
    }
    
    tx.source = 1;
    return tx;
}

@end

@implementation BTTxBuilderWithoutCharge {

}


- (BTTx *)buildTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey WithUnspendTxs:(NSArray *)unspendTxs andTx:(BTTx *)tx andChangeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey coin:(Coin)coin; {
    return nil;
}

- (BTTx *)buildTxWithOutputs:(NSArray *)outs toAddresses:(NSArray *)addresses amounts:(NSArray *)amounts changeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andTx:(BTTx *)tx coin:(Coin)coin{
    return nil;
}

@end

@implementation BTTxBuilderWithoutFee {

}


- (BTTx *)buildTxForAddress:(BTAddress *)address andScriptPubKey:(NSData *)scriptPubKey WithUnspendTxs:(NSArray *)unspendTxs andTx:(BTTx *)tx andChangeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey coin:(Coin)coin; {
    return nil;
}

- (BTTx *)buildTxWithOutputs:(NSArray *)outs toAddresses:(NSArray *)addresses amounts:(NSArray *)amounts changeAddress:(NSString *)changeAddress dynamicFeeBase:(uint64_t)dynamicFeeBase isNoPrivKey:(BOOL)isNoPrivKey andTx:(BTTx *)tx coin:(Coin)coin{
    return nil;
}
@end
