#ifndef RA2_BLOWFISH_H
#define RA2_BLOWFISH_H

#include <stdint.h>

typedef struct {
    int      is_keyed;
    uint32_t P_enc[18];
    uint32_t P_dec[18];
    uint32_t S[4][256];
} ra2_blowfish_t;

void ra2_bf_init(ra2_blowfish_t *bf);
void ra2_bf_submit_key(ra2_blowfish_t *bf, const uint8_t *key, int len);
int  ra2_bf_encrypt(const ra2_blowfish_t *bf, const uint8_t *src, int len, uint8_t *dst);
int  ra2_bf_decrypt(const ra2_blowfish_t *bf, const uint8_t *src, int len, uint8_t *dst);

#endif /* RA2_BLOWFISH_H */
