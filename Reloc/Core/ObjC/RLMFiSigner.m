#define __STDC_WANT_LIB_EXT1__ 1
#import "RLMFiSigner.h"
#import "RLASN1DER.h"
#include "RLMFiVaultData.h"
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>
#include <stdlib.h>
#include <string.h>

static const NSUInteger kRLMaxIdentityBytes = 16 * 1024;

// OID 1.2.840.10045.2.1 (id-ecPublicKey)
static const uint8_t kOIDECPublicKey[] = {0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01};
// OID 1.2.840.10045.3.1.7 (prime256v1 / secp256r1)
static const uint8_t kOIDPrime256v1[] = {0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07};

#if RL_MFI_VAULT_PRESENT
// Non-ASCII 4-byte domain separation tags (must match scripts/embed_mfi_vault.py).
static const uint8_t kRLDomainA[4] = {0x01, 0xA3, 0x5C, 0x91};
static const uint8_t kRLDomainM[4] = {0x02, 0xB4, 0x6D, 0x82};
static const uint8_t kRLDomainI[4] = {0x03, 0xC5, 0x7E, 0x73};
#endif

static void RLSecureZero(void *ptr, size_t len) {
    if (!ptr || len == 0) {
        return;
    }
#if defined(__APPLE__)
    (void)memset_s(ptr, len, 0, len);
#else
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) {
        *p++ = 0;
    }
#endif
    __asm__ volatile("" : : "r"(ptr) : "memory");
}

#if RL_MFI_VAULT_PRESENT
static BOOL RLConstantTimeEqual(const uint8_t *a, const uint8_t *b, size_t len) {
    volatile uint8_t diff = 0;
    for (size_t i = 0; i < len; i++) {
        diff |= (uint8_t)(a[i] ^ b[i]);
    }
    return diff == 0;
}
#endif

static NSError *RLMFiError(RLErrorCode code, NSString * _Nullable message) {
    NSDictionary *userInfo = message ? @{NSLocalizedDescriptionKey: message} : nil;
    return [NSError errorWithDomain:RLErrorDomain code:code userInfo:userInfo];
}

static NSData *RLRawRSToDER(NSData *rawRS) {
    const uint8_t *bytes = rawRS.bytes;

    NSMutableData * (^encodeInt)(const uint8_t *, NSUInteger) = ^NSMutableData *(const uint8_t *src, NSUInteger len) {
        NSUInteger start = 0;
        while (start < len - 1 && src[start] == 0x00) {
            start++;
        }
        NSUInteger trimmedLen = len - start;
        BOOL needsLeadingZero = (src[start] & 0x80) != 0;
        NSMutableData *out = [NSMutableData dataWithCapacity:2 + trimmedLen + (needsLeadingZero ? 1 : 0)];
        uint8_t tag = 0x02;
        uint8_t intLen = (uint8_t)(trimmedLen + (needsLeadingZero ? 1 : 0));
        [out appendBytes:&tag length:1];
        [out appendBytes:&intLen length:1];
        if (needsLeadingZero) {
            uint8_t zero = 0x00;
            [out appendBytes:&zero length:1];
        }
        [out appendBytes:src + start length:trimmedLen];
        return out;
    };

    NSData *rDER = encodeInt(bytes, 32);
    NSData *sDER = encodeInt(bytes + 32, 32);
    NSMutableData *seq = [NSMutableData dataWithCapacity:2 + rDER.length + sDER.length];
    uint8_t seqTag = 0x30;
    uint8_t seqLen = (uint8_t)(rDER.length + sDER.length);
    [seq appendBytes:&seqTag length:1];
    [seq appendBytes:&seqLen length:1];
    [seq appendData:rDER];
    [seq appendData:sDER];
    return seq;
}

@interface RLMFiSigner ()
- (nullable instancetype)initWithCertificateData:(NSData *)pkcs7Data
                                  rawScalarBytes:(const uint8_t *)scalarD
                                           error:(NSError * _Nullable * _Nullable)error;
@end

static __attribute__((visibility("hidden"))) RLMFiSigner * _Nullable
RLCreateEmbeddedMFiSigner(NSError * _Nullable * _Nullable error) {
#if !RL_MFI_VAULT_PRESENT
    if (error) {
        *error = RLMFiError(RLErrorInvalidIdentity, nil);
    }
    return nil;
#else
    const size_t blobLen = sizeof(kRLVBlob);
    if (blobLen < (4u + 1u + 32u) || blobLen > (4u + kRLMaxIdentityBytes + 32u)) {
        if (error) {
            *error = RLMFiError(RLErrorInvalidIdentity, nil);
        }
        return nil;
    }

    uint8_t seed[96];
    uint8_t aesKey[CC_SHA256_DIGEST_LENGTH];
    uint8_t macKey[CC_SHA256_DIGEST_LENGTH];
    uint8_t ivHash[CC_SHA256_DIGEST_LENGTH];
    uint8_t iv[kCCBlockSizeAES128];
    uint8_t expectedTag[CC_SHA256_DIGEST_LENGTH];
    CCCryptorRef cryptor = NULL;
    uint8_t *plain = NULL;
    NSData *certData = nil;
    RLMFiSigner *result = nil;

    memset(seed, 0, sizeof(seed));
    memset(aesKey, 0, sizeof(aesKey));
    memset(macKey, 0, sizeof(macKey));
    memset(ivHash, 0, sizeof(ivHash));
    memset(iv, 0, sizeof(iv));
    memset(expectedTag, 0, sizeof(expectedTag));

    for (size_t i = 0; i < sizeof(seed); i++) {
        uint8_t slot = kRLVPerm[i];
        if (slot >= 96u) {
            goto cleanup;
        }
        uint8_t masked = (slot < 32u)
            ? kRLVSeg0[slot]
            : ((slot < 64u) ? kRLVSeg1[slot - 32u] : kRLVSeg2[slot - 64u]);
        seed[i] = (uint8_t)(masked ^ (uint8_t)((slot * 0x5Du + 0xA7u) & 0xFFu));
    }

    CC_SHA256_CTX shaCtx;
    CC_SHA256_Init(&shaCtx);
    CC_SHA256_Update(&shaCtx, seed, 32);
    CC_SHA256_Update(&shaCtx, kRLDomainA, sizeof(kRLDomainA));
    CC_SHA256_Update(&shaCtx, seed + 32, 32);
    CC_SHA256_Final(aesKey, &shaCtx);

    CC_SHA256_Init(&shaCtx);
    CC_SHA256_Update(&shaCtx, seed + 32, 32);
    CC_SHA256_Update(&shaCtx, kRLDomainM, sizeof(kRLDomainM));
    CC_SHA256_Update(&shaCtx, seed + 64, 32);
    CC_SHA256_Final(macKey, &shaCtx);

    CC_SHA256_Init(&shaCtx);
    CC_SHA256_Update(&shaCtx, seed + 64, 32);
    CC_SHA256_Update(&shaCtx, kRLDomainI, sizeof(kRLDomainI));
    CC_SHA256_Update(&shaCtx, seed, 32);
    CC_SHA256_Final(ivHash, &shaCtx);
    memcpy(iv, ivHash, sizeof(iv));
    RLSecureZero(&shaCtx, sizeof(shaCtx));

    CCHmacContext hmacCtx;
    CCHmacInit(&hmacCtx, kCCHmacAlgSHA256, macKey, sizeof(macKey));
    CCHmacUpdate(&hmacCtx, iv, sizeof(iv));
    CCHmacUpdate(&hmacCtx, kRLVBlob, blobLen);
    CCHmacFinal(&hmacCtx, expectedTag);
    RLSecureZero(&hmacCtx, sizeof(hmacCtx));

    if (!RLConstantTimeEqual(expectedTag, kRLVTag, sizeof(expectedTag))) {
        goto cleanup;
    }

    plain = (uint8_t *)calloc(1, blobLen);
    if (!plain) {
        goto cleanup;
    }

    CCCryptorStatus ccStatus = CCCryptorCreateWithMode(
        kCCDecrypt,
        kCCModeCTR,
        kCCAlgorithmAES,
        ccNoPadding,
        iv,
        aesKey,
        sizeof(aesKey),
        NULL,
        0,
        0,
        kCCModeOptionCTR_BE,
        &cryptor
    );
    if (ccStatus != kCCSuccess || !cryptor) {
        goto cleanup;
    }

    size_t moved = 0;
    ccStatus = CCCryptorUpdate(cryptor, kRLVBlob, blobLen, plain, blobLen, &moved);
    if (ccStatus != kCCSuccess || moved > blobLen) {
        goto cleanup;
    }

    size_t finalMoved = 0;
    ccStatus = CCCryptorFinal(cryptor, plain + moved, blobLen - moved, &finalMoved);
    if (ccStatus != kCCSuccess || (moved + finalMoved) != blobLen) {
        goto cleanup;
    }

    uint32_t certLen = ((uint32_t)plain[0] << 24)
        | ((uint32_t)plain[1] << 16)
        | ((uint32_t)plain[2] << 8)
        | (uint32_t)plain[3];
    if (certLen == 0 || certLen > kRLMaxIdentityBytes || (size_t)certLen + 36u != blobLen) {
        goto cleanup;
    }

    certData = [NSData dataWithBytes:plain + 4 length:certLen];
    const uint8_t *scalarPtr = plain + 4 + certLen;
    result = [[RLMFiSigner alloc] initWithCertificateData:certData
                                           rawScalarBytes:scalarPtr
                                                    error:error];

cleanup:
    if (cryptor) {
        CCCryptorRelease(cryptor);
        cryptor = NULL;
    }
    if (plain) {
        RLSecureZero(plain, blobLen);
        free(plain);
        plain = NULL;
    }
    RLSecureZero(seed, sizeof(seed));
    RLSecureZero(aesKey, sizeof(aesKey));
    RLSecureZero(macKey, sizeof(macKey));
    RLSecureZero(ivHash, sizeof(ivHash));
    RLSecureZero(iv, sizeof(iv));
    RLSecureZero(expectedTag, sizeof(expectedTag));
    if (!result && error && !*error) {
        *error = RLMFiError(RLErrorInvalidIdentity, nil);
    }
    return result;
#endif
}

@implementation RLMFiSigner {
    SecKeyRef _privateKey;
    SecKeyRef _leafPublicKey;
}

- (void)dealloc {
    if (_privateKey) {
        CFRelease(_privateKey);
        _privateKey = NULL;
    }
    if (_leafPublicKey) {
        CFRelease(_leafPublicKey);
        _leafPublicKey = NULL;
    }
}

+ (nullable instancetype)embeddedSignerWithError:(NSError * _Nullable * _Nullable)error {
    return RLCreateEmbeddedMFiSigner(error);
}

- (nullable instancetype)initWithCertificateData:(NSData *)pkcs7Data
                                  privateKeyData:(NSData *)pkcs8Data
                                           error:(NSError * _Nullable * _Nullable)error {
    if (pkcs7Data.length == 0 || pkcs7Data.length > kRLMaxIdentityBytes ||
        pkcs8Data.length == 0 || pkcs8Data.length > kRLMaxIdentityBytes) {
        if (error) {
            *error = RLMFiError(RLErrorInvalidIdentity, @"Identity files must contain 1..16384 bytes");
        }
        return nil;
    }

    NSData *algOID = nil;
    NSData *paramOID = nil;
    NSData *innerKey = nil;
    if (!RLDERUnwrapPKCS8PrivateKey(pkcs8Data, &algOID, &paramOID, &innerKey, error)) {
        return nil;
    }

    if (algOID.length != sizeof(kOIDECPublicKey) ||
        memcmp(algOID.bytes, kOIDECPublicKey, sizeof(kOIDECPublicKey)) != 0 ||
        paramOID.length != sizeof(kOIDPrime256v1) ||
        memcmp(paramOID.bytes, kOIDPrime256v1, sizeof(kOIDPrime256v1)) != 0) {
        if (error) {
            *error = RLMFiError(RLErrorInvalidIdentity, @"Private key must be an EC P-256 (prime256v1) key");
        }
        return nil;
    }

    NSData *scalarD = RLDERExtractECP256PrivateScalar(innerKey, error);
    if (!scalarD || scalarD.length != 32) {
        return nil;
    }

    uint8_t scalarBuf[32];
    memcpy(scalarBuf, scalarD.bytes, sizeof(scalarBuf));
    self = [self initWithCertificateData:pkcs7Data rawScalarBytes:scalarBuf error:error];
    RLSecureZero(scalarBuf, sizeof(scalarBuf));
    return self;
}

- (nullable instancetype)initWithCertificateData:(NSData *)pkcs7Data
                                  rawScalarBytes:(const uint8_t *)scalarD
                                           error:(NSError * _Nullable * _Nullable)error {
    self = [super init];
    if (!self) return nil;

    if (pkcs7Data.length == 0 || pkcs7Data.length > kRLMaxIdentityBytes || !scalarD) {
        if (error) {
            *error = RLMFiError(RLErrorInvalidIdentity, @"Identity files must contain 1..16384 bytes");
        }
        return nil;
    }

    NSArray<NSData *> *certDERs = RLDERExtractPKCS7Certificates(pkcs7Data, error);
    if (!certDERs) {
        return nil;
    }

    // Match the private scalar against non-CA P-256 leaf certificates inside the PKCS#7 container.
    // On iOS, SecKeyCreateWithData expects ANSI X9.63 private key layout: 04 || X(32) || Y(32) || D(32).
    // We assemble the 97-byte X9.63 representation on the stack, wrap it with zero-copy CFData,
    // and scrub the stack buffer with memset_s immediately after SecKeyCreateWithData returns.
    uint8_t testDigestBytes[32];
    for (int i = 0; i < 32; i++) testDigestBytes[i] = (uint8_t)(0xA5 ^ i);
    NSData *testDigest = [NSData dataWithBytes:testDigestBytes length:sizeof(testDigestBytes)];

    NSUInteger matchingLeaves = 0;
    SecKeyRef matchedPrivKey = NULL;
    SecKeyRef matchedPubKey = NULL;
    NSString *matchedSubject = @"Unknown Certificate";

    NSDictionary *privAttrs = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPrivate,
        (__bridge id)kSecAttrKeySizeInBits: @256,
    };

    for (NSData *certDER in certDERs) {
        if (RLDERIsCertificateCA(certDER)) {
            continue;
        }
        SecCertificateRef certRef = SecCertificateCreateWithData(kCFAllocatorDefault, (__bridge CFDataRef)certDER);
        if (!certRef) {
            continue;
        }
        SecKeyRef pubKey = SecCertificateCopyKey(certRef);
        if (!pubKey) {
            CFRelease(certRef);
            continue;
        }

        CFErrorRef pubExportErr = NULL;
        NSData *pubX963 = CFBridgingRelease(SecKeyCopyExternalRepresentation(pubKey, &pubExportErr));
        if (pubExportErr) CFRelease(pubExportErr);

        // Uncompressed P-256 point is 65 bytes starting with 0x04
        if (pubX963.length == 65 && ((const uint8_t *)pubX963.bytes)[0] == 0x04) {
            uint8_t x963[97];
            memcpy(x963, pubX963.bytes, 65);
            memcpy(x963 + 65, scalarD, 32);

            CFDataRef x963Ref = CFDataCreateWithBytesNoCopy(
                kCFAllocatorDefault,
                x963,
                sizeof(x963),
                kCFAllocatorNull
            );

            SecKeyRef candidatePriv = NULL;
            if (x963Ref) {
                CFErrorRef keyErr = NULL;
                candidatePriv = SecKeyCreateWithData(
                    x963Ref,
                    (__bridge CFDictionaryRef)privAttrs,
                    &keyErr
                );
                if (keyErr) CFRelease(keyErr);
                CFRelease(x963Ref);
            }
            RLSecureZero(x963, sizeof(x963));

            if (candidatePriv) {
                CFErrorRef signErr = NULL;
                NSData *testSig = CFBridgingRelease(SecKeyCreateSignature(candidatePriv,
                                                                          kSecKeyAlgorithmECDSASignatureDigestX962SHA256,
                                                                          (__bridge CFDataRef)testDigest,
                                                                          &signErr));
                if (signErr) CFRelease(signErr);

                BOOL verified = NO;
                if (testSig) {
                    CFErrorRef verifyErr = NULL;
                    verified = SecKeyVerifySignature(pubKey,
                                                     kSecKeyAlgorithmECDSASignatureDigestX962SHA256,
                                                     (__bridge CFDataRef)testDigest,
                                                     (__bridge CFDataRef)testSig,
                                                     &verifyErr);
                    if (verifyErr) CFRelease(verifyErr);
                }

                if (verified) {
                    matchingLeaves++;
                    if (matchingLeaves == 1) {
                        matchedPrivKey = (SecKeyRef)CFRetain(candidatePriv);
                        matchedPubKey = (SecKeyRef)CFRetain(pubKey);
                        NSString *summary = CFBridgingRelease(SecCertificateCopySubjectSummary(certRef));
                        if (summary.length > 0) {
                            matchedSubject = summary;
                        }
                    }
                }
                CFRelease(candidatePriv);
            }
        }

        CFRelease(pubKey);
        CFRelease(certRef);
    }

    if (matchingLeaves != 1 || !matchedPrivKey || !matchedPubKey) {
        if (matchedPrivKey) CFRelease(matchedPrivKey);
        if (matchedPubKey) CFRelease(matchedPubKey);
        if (error) {
            *error = RLMFiError(RLErrorInvalidIdentity, @"Private key must match exactly one non-CA P-256 leaf certificate");
        }
        return nil;
    }

    _privateKey = matchedPrivKey;
    _leafPublicKey = matchedPubKey;
    _certificateContainerData = [pkcs7Data copy];
    _leafSubjectSummary = [matchedSubject copy];
    _certificateCount = certDERs.count;
    return self;
}

- (nullable NSData *)signChallenge:(NSData *)challenge
                             error:(NSError * _Nullable * _Nullable)error {
    if (challenge.length != 32) {
        if (error) {
            *error = RLMFiError(RLErrorInvalidChallenge, @"MFi-v3 challenge must be exactly 32 bytes (prehashed SHA-256)");
        }
        return nil;
    }

    CFErrorRef cfError = NULL;
    NSData *derSig = CFBridgingRelease(SecKeyCreateSignature(_privateKey,
                                                             kSecKeyAlgorithmECDSASignatureDigestX962SHA256,
                                                             (__bridge CFDataRef)challenge,
                                                             &cfError));
    if (!derSig) {
        NSError *nsErr = CFBridgingRelease(cfError);
        if (error) {
            *error = nsErr ?: RLMFiError(RLErrorSigningFailed, @"ECDSA P-256 prehashed signing failed");
        }
        return nil;
    }

    return RLDERDecodeECDSASignatureToRawRS(derSig, error);
}

- (BOOL)verifyRawSignature:(NSData *)rawRS
              forChallenge:(NSData *)challenge
                     error:(NSError * _Nullable * _Nullable)error {
    if (rawRS.length != 64 || challenge.length != 32) {
        if (error) {
            *error = RLMFiError(RLErrorSigningFailed, @"Expected 64-byte signature and 32-byte digest");
        }
        return NO;
    }

    NSData *derSig = RLRawRSToDER(rawRS);
    CFErrorRef cfError = NULL;
    BOOL ok = SecKeyVerifySignature(_leafPublicKey,
                                    kSecKeyAlgorithmECDSASignatureDigestX962SHA256,
                                    (__bridge CFDataRef)challenge,
                                    (__bridge CFDataRef)derSig,
                                    &cfError);
    if (!ok && cfError) {
        NSError *nsErr = CFBridgingRelease(cfError);
        if (error) *error = nsErr;
    } else if (cfError) {
        CFRelease(cfError);
    }
    return ok;
}

@end
