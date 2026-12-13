/* CC_MD5 as libSystem's CommonCrypto exports it (only what diskarbitrationd calls). */
#pragma once
#include <stdint.h>
typedef uint32_t CC_LONG;
#define CC_MD5_DIGEST_LENGTH 16
typedef struct { CC_LONG A, B, C, D, Nl, Nh, data[16]; int num; } CC_MD5_CTX;
int CC_MD5_Init(CC_MD5_CTX *c);
int CC_MD5_Update(CC_MD5_CTX *c, const void *data, CC_LONG len);
int CC_MD5_Final(unsigned char *md, CC_MD5_CTX *c);
unsigned char *CC_MD5(const void *data, CC_LONG len, unsigned char *md);
#define CC_SHA256_DIGEST_LENGTH 32
typedef struct { CC_LONG count[2], hash[8], wbuf[16]; } CC_SHA256_CTX;
int CC_SHA256_Init(CC_SHA256_CTX *c);
int CC_SHA256_Update(CC_SHA256_CTX *c, const void *data, CC_LONG len);
int CC_SHA256_Final(unsigned char *md, CC_SHA256_CTX *c);
