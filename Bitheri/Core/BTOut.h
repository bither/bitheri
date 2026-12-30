//
//  BTOut.h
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
//  limitations under the License.#import <Foundation/Foundation.h>


@class BTTx;
@class BTHDAccount;
typedef enum {
    unspent = 0,
    spent = 1,
    reloadUnspent = 2,
    reloadSpent = 3
} OUT_STATUS;

@interface BTOut : NSObject

@property(nonatomic, copy) NSData *txHash;
@property uint outSn;
@property(nonatomic, copy) NSData *outScript;
@property uint64_t outValue;
@property int outStatus;
// History can also infer reloadSpent from an address mismatch.
@property(nonatomic, readonly) BOOL hasExplicitSpend;
// Transient history metadata. A spend outside the requested addresses is evidence only.
@property(nonatomic, weak) BTHDAccount *monitoredSpendOwner;
@property(nonatomic) BOOL supplementalSpend;
@property(nonatomic, copy) NSString *outAddress;

@property uint64_t coinDepth;
// HD coin selection loads outputs without their parent transactions.
@property BOOL pendingReceipt;

@property(nonatomic, weak) BTTx *tx;

@property int hdAccountId;

- (instancetype)initWithTx:(BTTx *)tx outDict:(NSDictionary *)outDict unspentOutAddress:(NSString *)unspentOutAddress;

- (instancetype)initWithTx:(BTTx *)tx blockchairJsonObject:(NSDictionary *)blockchairJsonObject;

- (BOOL)isReload;

@end
