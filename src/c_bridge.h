#ifndef LV_C_BRIDGE_H
#define LV_C_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LvShaper LvShaper;

typedef struct LvGlyphCluster {
    uint32_t byte_offset;
    float x_start;
    float x_end;
} LvGlyphCluster;

uint8_t* lv_decode_image_rgba(const uint8_t* data, size_t len, int* out_w, int* out_h);
void lv_free_image(uint8_t* pixels);

uint8_t* lv_gb18030_to_utf8(const uint8_t* data, size_t len, size_t* out_len);
void lv_free_buf(void* ptr);

/* Returns 0 on success; caller frees `*out_log_probs` via `lv_free_buf`. */
int lv_ort_run_mms(
    const char* ort_lib_path,
    const char* model_path,
    int num_threads,
    const float* samples,
    size_t num_samples,
    float** out_log_probs,
    size_t* out_frames,
    size_t* out_vocab
);

LvShaper* lv_shaper_create(
    const uint8_t* inter_ttf, size_t inter_len,
    const uint8_t* cn_bold_ttf, size_t cn_bold_len,
    const uint8_t* cn_med_ttf, size_t cn_med_len
);
void lv_shaper_destroy(LvShaper* shaper);

/* style: 0 = bold (CN Bold + Inter), 1 = medium (CN Medium + Inter) */
float lv_measure_text(
    LvShaper* shaper,
    const uint8_t* utf8,
    size_t len,
    int style,
    float size_px,
    float weight
);

float lv_render_text(
    LvShaper* shaper,
    const uint8_t* utf8,
    size_t len,
    int style,
    float size_px,
    float weight,
    uint8_t* dst,
    int dst_w,
    int dst_h,
    int dst_stride,
    float start_x,
    float baseline_y,
    LvGlyphCluster* out_clusters,
    size_t max_clusters,
    size_t* out_num_clusters
);

#ifdef __cplusplus
}
#endif

#endif
