#ifndef RA2_MIX_ARCHIVE_H
#define RA2_MIX_ARCHIVE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t id;
    uint32_t offset; /* byte offset relative to start of this archive or sub-MIX */
    uint32_t size;
} ra2_mix_entry_t;

typedef struct {
    uint32_t flags;
    uint32_t body_offset;
    uint32_t data_size;
    uint32_t count;
    ra2_mix_entry_t *entries;
} ra2_mix_index_t;

uint32_t ra2_mix_hash_name(const char *filename);

/* Parses a Westwood RA2/YR MIX header (unencrypted or RSA-40 + Blowfish ECB encrypted).
 * Returns:
 *   0  on success (caller frees out_index via ra2_mix_free_index),
 *  -2  if header_bytes_len < *out_needed_header_bytes (caller re-reads exact header bytes),
 *  -1  on malformed or out-of-bounds header.
 */
int32_t ra2_mix_parse_header(const uint8_t *header_bytes,
                             uint64_t header_bytes_len,
                             uint64_t archive_total_size,
                             ra2_mix_index_t *out_index,
                             uint64_t *out_needed_header_bytes);

const ra2_mix_entry_t *ra2_mix_find_id(const ra2_mix_index_t *index, uint32_t id);
const ra2_mix_entry_t *ra2_mix_find_file(const ra2_mix_index_t *index, const char *filename);
void ra2_mix_free_index(ra2_mix_index_t *index);

/* Encrypts an 8-byte-aligned MIX index header using the Blowfish key derived from key_source[80]
 * via Westwood's RSA-40 public exponent (e=65537). Used by unit tests to synthesize valid
 * 0x00020000 encrypted MIX fixtures without shipping copyrighted game archives.
 */
void ra2_mix_encrypt_header(const uint8_t *key_source_80,
                            const uint8_t *plain_hdr,
                            uint64_t plain_len,
                            uint8_t *out_enc_hdr);

/* Decompresses a Base64-decoded Westwood [PreviewPack] chunk stream
 * ([uint16_t comp_len, uint16_t uncomp_len, payload...]) using LZO1X-1
 * (NewINIFormat=4, all official RA2/YR maps) with Format80 LCW fallback.
 * Writes exact expected_rgb_len (width * height * 3) RGB888 bytes into out_rgb.
 * Returns 0 on exact success, -1 on malformed, dummy, or truncated input.
 */
int32_t ra2_mix_decompress_preview_pack(const uint8_t *packed,
                                        uint64_t packed_len,
                                        uint8_t *out_rgb,
                                        uint64_t expected_rgb_len);

/* Encodes raw RGB888 preview bytes into a valid Westwood LZO1X [PreviewPack]
 * chunk stream (<= 8192 uncompressed bytes per chunk) for unit test fixtures.
 * When out_packed is NULL, returns the exact required buffer capacity in bytes.
 * Returns the number of bytes written on success, or 0 on invalid arguments.
 */
uint64_t ra2_mix_encode_preview_pack_lzo(const uint8_t *src_rgb,
                                         uint64_t src_rgb_len,
                                         uint8_t *out_packed,
                                         uint64_t out_packed_cap);

#ifdef __cplusplus
}
#endif

#endif /* RA2_MIX_ARCHIVE_H */
