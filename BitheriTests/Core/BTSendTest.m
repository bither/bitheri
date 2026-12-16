//
//  BTSendTest.m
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

#import <XCTest/XCTest.h>
#import "BTTxProvider.h"
#import "NSString+Base58.h"
#import "NSData+Hash.h"
#import "BTAddress.h"
#import "BTBlockChain.h"
#import "BTSettings.h"
#import "BTTestHelper.h"
#import "BTIn.h"
#import "BTOut.h"

@interface BTSendTest : XCTestCase

@end

@implementation BTSendTest{
    BTTxProvider *provider;
    NSString *bitherAddr;
    NSString *satoshiAddr;
}

- (void)setUp
{
    [super setUp];
    // Put setup code here. This method is called before the invocation of each test method in the class.
    [BTTestHelper setup];
    provider = [BTTxProvider instance];
    bitherAddr = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    satoshiAddr = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
}

- (void)tearDown
{
    // Put teardown code here. This method is called after the invocation of each test method in the class.
    [super tearDown];
}

- (BTBlock *)sampleBoundary {
    BTBlock *block = [BTBlock blockWithMessage:(@"00e0a628f35c793db65a724843b054e894fe3aca2b233df807b901000000000000000000"
                                               @"07c800182295e6278f4f7478317b213d1b542c2dde120eafe214855d495c94add8f41c6b09170217400abc28").hexToData];
    block.blockNo = 979776;
    return block;
}

- (void)testSendWithoutFee;{
    BTAddress *address = [[BTAddress alloc] initWithAddress:@"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3" encryptPrivKey:nil pubKey:[NSData new] hasPrivKey:YES isXRandom:NO];

    BTBlock *boundary = [self sampleBoundary];
    XCTAssertTrue([[BTBlockChain instance] addSPVBlock:boundary]);

    BTTx *txItem1 = [self formatTx:@[@"00000000000000000000000000000002", @(boundary.blockNo - 100), @[@[@0, @"00000000000000000000000000000001", @0]], @[
            @[@0, @"1", @1000000, @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3"]
    ]
    ]];
    [provider add:txItem1];

    NSError *error;
    BTTx *tx = [address txForAmounts:@[@(1000000)] andAddress:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:@[@(1000000)]]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000002" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    // second tx 's coin depth is small than first tx, so use first tx
    BTTx *txItem2 = [self formatTx:@[@"00000000000000000000000000000004", @(boundary.blockNo - 98), @[@[@0, @"00000000000000000000000000000003", @0]], @[
            @[@0, @"2", @1000000, @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3"]
    ]
    ]];
    [provider add:txItem2];

    tx = [address txForAmounts:@[@(990000)] andAddress:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:@[@(990000)]]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000002" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    // third tx 's coin depth is more than first tx, so use third tx
    BTTx *txItem3 = [self formatTx:@[@"00000000000000000000000000000006", @(boundary.blockNo - 96), @[@[@0, @"00000000000000000000000000000005", @0]], @[
            @[@0, @"3", @5000000, @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3"]
    ]
    ]];
    [provider add:txItem3];

    tx = [address txForAmounts:@[@(1000000)] andAddress:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    NSArray *array = @[[NSNumber numberWithUnsignedLongLong:1000000], [NSNumber numberWithUnsignedLongLong:3990000]];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000006" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    // todo: not imp, I think should like this
//    tx = [address calculateTxWithAmounts:@[@(4950000)] andAddress:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"]];
//    XCTAssertEqual(2, [self getInIndexes:tx].count);
//    array = @[[NSNumber numberWithUnsignedLongLong:4950000], [NSNumber numberWithUnsignedLongLong:150000]];
//    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
//    array = @[[[@"00000000000000000000000000000006" hexToData] reverse], [[@"00000000000000000000000000000002" hexToData] reverse]];
//    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:array]);
//    array = @[@(0), @(0)];
//    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:array]);
}

- (void)testSendWithFee;{
//    [BTSettings instance].feeBase = 100000;
    BTAddress *address = [[BTAddress alloc] initWithAddress:bitherAddr encryptPrivKey:nil pubKey:[NSData new] hasPrivKey:YES isXRandom:NO];

    BTBlock *boundary = [self sampleBoundary];
    XCTAssertTrue([[BTBlockChain instance] addSPVBlock:boundary]);

    BTTx *txItem1 = [self formatTx:@[@"00000000000000000000000000000002", @(boundary.blockNo - 100), @[@[@0, @"00000000000000000000000000000001", @0]], @[
            @[@0, @"1", @100000, bitherAddr]
    ]
    ]];
    [provider add:txItem1];

    NSError *error;
    BTTx *tx = [address txForAmounts:@[@(90000)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    NSArray *array = @[@(90000)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:@[satoshiAddr]]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000002" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    tx = [address txForAmounts:@[@(80000)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    array = @[@(80000), @(10000)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    array = @[satoshiAddr, bitherAddr];
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000002" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    tx = [address txForAmounts:@[@(89999)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    array = @[@(89999), @(1)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    array = @[satoshiAddr, bitherAddr];
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000002" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    // when change < fee per kb, and add change will cause increase fee. so ignore change is a good option.
    NSMutableArray *amounts1 = [NSMutableArray new];
    NSMutableArray *addresses1 = [NSMutableArray new];
    for (int i = 0; i < 24; i++){
        [amounts1 addObject:@(3560)];
        [addresses1 addObject:satoshiAddr];
    }
//    tx = [address txForAmounts:amounts1 andAddress:addresses1];
//    XCTAssertEqual(1, [self getInIndexes:tx].count);
//    XCTAssertEqual(24, [self getOutAddresses:tx].count);

    BTTx *txItem2 = [self formatTx:@[@"00000000000000000000000000000004", @(boundary.blockNo - 98), @[@[@0, @"00000000000000000000000000000003", @0]], @[
            @[@0, @"2", @100000, @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3"]
    ]
    ]];
    [provider add:txItem2];

    tx = [address txForAmounts:@[@(90000)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    array = @[@(90000)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:@[satoshiAddr]]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000002" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    tx = [address txForAmounts:@[@(80000)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    array = @[@(80000), @(10000)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    array = @[satoshiAddr, bitherAddr];
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000002" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    tx = [address txForAmounts:@[@(89999)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(2, [self getInIndexes:tx].count);
    array = @[@(89999), @(100001)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    array = @[satoshiAddr, bitherAddr];
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:array]);
    array = @[[[@"00000000000000000000000000000002" hexToData] reverse], [[@"00000000000000000000000000000004" hexToData] reverse]];
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:array]);
    array = @[@(0), @(0)];
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:array]);

//    tx = [address txForAmounts:amounts1 andAddress:addresses1];
//    XCTAssertEqual(1, [self getInIndexes:tx].count);
//    XCTAssertEqual(24, [self getOutAddresses:tx].count);

    BTTx *txItem3 = [self formatTx:@[@"00000000000000000000000000000006", @(boundary.blockNo - 96), @[@[@0, @"00000000000000000000000000000005", @0]], @[
            @[@0, @"3", @500000, @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3"]
    ]
    ]];
    [provider add:txItem3];

    tx = [address txForAmounts:@[@(90000)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    array = @[@(90000), @(400000)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    array = @[satoshiAddr, bitherAddr];
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000006" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    tx = [address txForAmounts:@[@(80000)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    array = @[@(80000), @(410000)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    array = @[satoshiAddr, bitherAddr];
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:array]);
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:@[[[@"00000000000000000000000000000006" hexToData] reverse]]]);
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:@[@(0)]]);

    tx = [address txForAmounts:@[@(89999)] andAddress:@[satoshiAddr] andError:&error];
    XCTAssertEqual(1, [self getInIndexes:tx].count);
    array = @[@(89999), @(400001)];
    XCTAssert([self isArrayEqual:[self getOutAmounts:tx] and:array]);
    array = @[satoshiAddr, bitherAddr];
    XCTAssert([self isArrayEqual:[self getOutAddresses:tx] and:array]);
    array = @[[[@"00000000000000000000000000000006" hexToData] reverse]];
    XCTAssert([self isArrayEqual:[self getInHashes:tx] and:array]);
    array = @[@(0)];
    XCTAssert([self isArrayEqual:[self getInIndexes:tx] and:array]);

    // unfortunately, it doesn't the best choice.
//    tx = [address txForAmounts:amounts1 andAddress:addresses1];
//    XCTAssertEqual(1, [self getInIndexes:tx].count);
//    XCTAssertEqual(25, [self getOutAddresses:tx].count);
//    XCTAssertEqual(394560, [[self getOutAmounts:tx][24] unsignedLongLongValue]);

}

- (BOOL)isArrayEqual:(NSArray *)array1 and:(NSArray *)array2;{
    if ([array1 count] != [array2 count]) return NO;
    for (NSUInteger i = 0; i < [array1 count]; i++) {
        if (![array1[i] isEqual:array2[i]])
            return NO;
    }
    return YES;
}

- (BTTx *)formatTx:(NSArray *)array;{
    BTTx *txItem = [BTTx new];
    txItem.txHash = [[array[0] hexToData] reverse];
    txItem.blockNo = [array[1] unsignedIntValue];
    txItem.ins = [NSMutableArray new];
    for (NSArray *sub in array[2]) {
        BTIn *inItem = [BTIn new];
        inItem.txHash = txItem.txHash;
        inItem.inSn = [sub[0] unsignedIntValue];
        inItem.prevTxHash = [[sub[1] hexToData] reverse];
        inItem.prevOutSn = [sub[2] unsignedIntValue];
        inItem.tx = txItem;
        [txItem.ins addObject:inItem];
    }
    txItem.outs = [NSMutableArray new];
    for (NSArray *sub in array[3]) {
        BTOut *outItem = [BTOut new];
        outItem.txHash = txItem.txHash;
        outItem.outSn = [sub[0] unsignedIntValue];
        outItem.outScript = [[sub[1] hexToData] reverse];
        outItem.outValue = [sub[2] unsignedLongLongValue];
        outItem.outAddress = sub[3];
        outItem.tx = txItem;
        outItem.outStatus = unspent;
        [txItem.outs addObject:outItem];
    }
    return txItem;
}

- (NSArray *)getInHashes:(BTTx *) tx {
    NSMutableArray *result = [NSMutableArray new];
    for (BTIn *in in tx.ins) {
        [result addObject:in.prevTxHash];
    }
    return result;
}

- (NSArray *)getInIndexes:(BTTx *) tx {
    NSMutableArray *result = [NSMutableArray new];
    for (BTIn *in in tx.ins) {
        [result addObject:@(in.prevOutSn)];
    }
    return result;
}

- (NSArray *)getOutAmounts:(BTTx *) tx {
    NSMutableArray *result = [NSMutableArray new];
    for (BTOut *out in tx.outs) {
        [result addObject:@(out.outValue)];
    }
    return result;
}

- (NSArray *)getOutAddresses:(BTTx *) tx {
    NSMutableArray *result = [NSMutableArray new];
    for (BTOut *out in tx.outs) {
        [result addObject:out.outAddress ?: [NSNull null]];
    }
    return result;
}

@end
