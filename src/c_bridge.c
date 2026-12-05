#include "c_bridge.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dlfcn.h>
#include <iconv.h>
#endif

#include "onnxruntime_c_api.h"

#define STB_IMAGE_IMPLEMENTATION
#define STBI_NO_PSD
#define STBI_NO_TGA
#define STBI_NO_HDR
#define STBI_NO_PIC
#define STBI_NO_PNM
#include "stb_image.h"

#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_MULTIPLE_MASTERS_H
#include FT_OUTLINE_H

#include <hb.h>
#include <hb-ft.h>

uint8_t* lv_decode_image_rgba(const uint8_t* data, size_t len, int* out_w, int* out_h) {
    if (!data || len == 0 || len > 0x7fffffff) return NULL;
    int comp = 0;
    return stbi_load_from_memory(data, (int)len, out_w, out_h, &comp, 4);
}

void lv_free_image(uint8_t* pixels) {
    if (pixels) stbi_image_free(pixels);
}

struct LvShaper {
    FT_Library ft;
    FT_Face faces[4]; /* 0: Inter, 1: CN Bold, 2: CN Medium, 3: System Fallback */
    hb_font_t* hb_fonts[4];
    int fallback_checked;
    hb_buffer_t* buf;
};

static void try_load_fallback_face(LvShaper* s) {
    if (s->fallback_checked) return;
    s->fallback_checked = 1;
    static const char* candidates[] = {
#ifdef _WIN32
        "C:\\Windows\\Fonts\\malgunbd.ttf",
        "C:\\Windows\\Fonts\\malgun.ttf",
        "C:\\Windows\\Fonts\\msyhbd.ttc",
        "C:\\Windows\\Fonts\\msgothic.ttc",
#else
        "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
        "/usr/share/fonts/truetype/noto/NotoSansCJK-Bold.ttc",
        "/usr/share/fonts/noto-cjk/NotoSansCJK-Bold.ttc",
        "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
#endif
        NULL
    };
    for (int i = 0; candidates[i] != NULL; ++i) {
        FT_Face face = NULL;
        if (FT_New_Face(s->ft, candidates[i], 0, &face) == 0 && face != NULL) {
            FT_Select_Charmap(face, FT_ENCODING_UNICODE);
            s->faces[3] = face;
            s->hb_fonts[3] = hb_ft_font_create_referenced(face);
            return;
        }
    }
}

LvShaper* lv_shaper_create(
    const uint8_t* inter_ttf, size_t inter_len,
    const uint8_t* cn_bold_ttf, size_t cn_bold_len,
    const uint8_t* cn_med_ttf, size_t cn_med_len
) {
    LvShaper* s = (LvShaper*)calloc(1, sizeof(LvShaper));
    if (!s) return NULL;
    if (FT_Init_FreeType(&s->ft) != 0) {
        free(s);
        return NULL;
    }
    if (FT_New_Memory_Face(s->ft, inter_ttf, (FT_Long)inter_len, 0, &s->faces[0]) != 0 ||
        FT_New_Memory_Face(s->ft, cn_bold_ttf, (FT_Long)cn_bold_len, 0, &s->faces[1]) != 0 ||
        FT_New_Memory_Face(s->ft, cn_med_ttf, (FT_Long)cn_med_len, 0, &s->faces[2]) != 0) {
        lv_shaper_destroy(s);
        return NULL;
    }
    for (int i = 0; i < 3; ++i) {
        FT_Select_Charmap(s->faces[i], FT_ENCODING_UNICODE);
        s->hb_fonts[i] = hb_ft_font_create_referenced(s->faces[i]);
    }
    s->buf = hb_buffer_create();
    return s;
}

void lv_shaper_destroy(LvShaper* s) {
    if (!s) return;
    if (s->buf) hb_buffer_destroy(s->buf);
    for (int i = 0; i < 4; ++i) {
        if (s->hb_fonts[i]) hb_font_destroy(s->hb_fonts[i]);
        if (s->faces[i]) FT_Done_Face(s->faces[i]);
    }
    if (s->ft) FT_Done_FreeType(s->ft);
    free(s);
}

static uint32_t next_utf8(const uint8_t* s, size_t len, size_t* idx) {
    size_t i = *idx;
    if (i >= len) return 0;
    uint8_t c = s[i];
    if (c < 0x80) {
        *idx = i + 1;
        return c;
    } else if ((c & 0xE0) == 0xC0 && i + 1 < len) {
        *idx = i + 2;
        return ((uint32_t)(c & 0x1F) << 6) | (uint32_t)(s[i + 1] & 0x3F);
    } else if ((c & 0xF0) == 0xE0 && i + 2 < len) {
        *idx = i + 3;
        return ((uint32_t)(c & 0x0F) << 12) | ((uint32_t)(s[i + 1] & 0x3F) << 6) | (uint32_t)(s[i + 2] & 0x3F);
    } else if ((c & 0xF8) == 0xF0 && i + 3 < len) {
        *idx = i + 4;
        return ((uint32_t)(c & 0x07) << 18) | ((uint32_t)(s[i + 1] & 0x3F) << 12) |
               ((uint32_t)(s[i + 2] & 0x3F) << 6) | (uint32_t)(s[i + 3] & 0x3F);
    }
    *idx = i + 1;
    return 0xFFFD;
}

static int is_cjk_or_fullwidth(uint32_t cp) {
    return (cp >= 0x2E80 && cp <= 0x9FFF) ||
           (cp >= 0xF900 && cp <= 0xFAFF) ||
           (cp >= 0xFE30 && cp <= 0xFE6F) ||
           (cp >= 0xFF00 && cp <= 0xFFEF) ||
           (cp >= 0x20000 && cp <= 0x2FA1F);
}

static int is_hangul(uint32_t cp) {
    return (cp >= 0xAC00 && cp <= 0xD7A3) ||
           (cp >= 0x1100 && cp <= 0x11FF) ||
           (cp >= 0x3130 && cp <= 0x318F);
}

static int is_neutral_space_or_punct(uint32_t cp) {
    return cp == ' ' || cp == '\t' || cp == '/' || cp == '-' ||
           cp == '(' || cp == ')' || cp == '[' || cp == ']' ||
           cp == '.' || cp == ',' || cp == '!' || cp == '?' ||
           cp == ':' || cp == ';' || cp == 0x00B7 || cp == 0x2026 || cp == 0x2014;
}

static int pick_font_for_cp(LvShaper* s, uint32_t cp, int cn_slot, int prev_font) {
    if (is_neutral_space_or_punct(cp) && prev_font >= 0 && s->faces[prev_font] != NULL) {
        if (FT_Get_Char_Index(s->faces[prev_font], cp) != 0) return prev_font;
    }
    if (is_hangul(cp)) {
        try_load_fallback_face(s);
        if (s->faces[3] && FT_Get_Char_Index(s->faces[3], cp) != 0) return 3;
        if (FT_Get_Char_Index(s->faces[cn_slot], cp) != 0) return cn_slot;
    }
    if (is_cjk_or_fullwidth(cp)) {
        if (FT_Get_Char_Index(s->faces[cn_slot], cp) != 0) return cn_slot;
        try_load_fallback_face(s);
        if (s->faces[3] && FT_Get_Char_Index(s->faces[3], cp) != 0) return 3;
    }
    if (FT_Get_Char_Index(s->faces[0], cp) != 0) return 0;
    if (FT_Get_Char_Index(s->faces[cn_slot], cp) != 0) return cn_slot;
    try_load_fallback_face(s);
    if (s->faces[3] && FT_Get_Char_Index(s->faces[3], cp) != 0) return 3;
    return cn_slot;
}

static void configure_face_size(LvShaper* s, int font_id, float size_px, float weight) {
    FT_Face face = s->faces[font_id];
    if (!face) return;
    /* Match optical size harmony: Inter was 80px when CN was 78px in original design */
    float target_px = (font_id == 0) ? (size_px * 1.022f) : size_px;
    FT_F26Dot6 sz = (FT_F26Dot6)llroundf(target_px * 64.0f);
    FT_Set_Char_Size(face, sz, sz, 72, 72);

    if (font_id == 0) {
        FT_Fixed coords[2];
        coords[0] = (FT_Fixed)(32 * 65536); /* opsz = 32 */
        coords[1] = (FT_Fixed)llroundf(weight * 65536.0f); /* wght */
        FT_Set_Var_Design_Coordinates(face, 2, coords);

        hb_variation_t vars[2];
        vars[0].tag = HB_TAG('o', 'p', 's', 'z');
        vars[0].value = 32.0f;
        vars[1].tag = HB_TAG('w', 'g', 'h', 't');
        vars[1].value = weight;
        hb_font_set_variations(s->hb_fonts[0], vars, 2);
    }
    hb_ft_font_changed(s->hb_fonts[font_id]);
}

static float shape_or_render(
    LvShaper* s,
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
) {
    if (out_num_clusters) *out_num_clusters = 0;
    if (!s || !utf8 || len == 0) return 0.0f;

    int cn_slot = (style == 1) ? 2 : 1;
    float pen_x = start_x;
    size_t cluster_count = 0;

    size_t pos = 0;
    int prev_font = -1;
    while (pos < len) {
        size_t run_start = pos;
        size_t next_pos = pos;
        uint32_t cp = next_utf8(utf8, len, &next_pos);
        int run_font = pick_font_for_cp(s, cp, cn_slot, prev_font);
        pos = next_pos;

        while (pos < len) {
            size_t peek = pos;
            uint32_t ncp = next_utf8(utf8, len, &peek);
            int nf = pick_font_for_cp(s, ncp, cn_slot, run_font);
            if (nf != run_font) break;
            pos = peek;
        }
        size_t run_end = pos;
        prev_font = run_font;

        configure_face_size(s, run_font, size_px, weight);
        hb_buffer_reset(s->buf);
        hb_buffer_add_utf8(s->buf, (const char*)(utf8 + run_start), (int)(run_end - run_start), 0, (int)(run_end - run_start));
        hb_buffer_guess_segment_properties(s->buf);
        hb_shape(s->hb_fonts[run_font], s->buf, NULL, 0);

        unsigned int glyph_count = 0;
        hb_glyph_info_t* infos = hb_buffer_get_glyph_infos(s->buf, &glyph_count);
        hb_glyph_position_t* positions = hb_buffer_get_glyph_positions(s->buf, &glyph_count);

        FT_Face face = s->faces[run_font];
        for (unsigned int g = 0; g < glyph_count; ++g) {
            float x_adv = (float)positions[g].x_advance / 64.0f;
            float x_off = (float)positions[g].x_offset / 64.0f;
            float y_off = (float)positions[g].y_offset / 64.0f;

            uint32_t abs_cluster = (uint32_t)run_start + infos[g].cluster;
            if (out_clusters && cluster_count < max_clusters) {
                if (cluster_count > 0 && out_clusters[cluster_count - 1].byte_offset == abs_cluster) {
                    out_clusters[cluster_count - 1].x_end = pen_x + x_adv;
                } else {
                    out_clusters[cluster_count].byte_offset = abs_cluster;
                    out_clusters[cluster_count].x_start = pen_x;
                    out_clusters[cluster_count].x_end = pen_x + x_adv;
                    cluster_count += 1;
                }
            }

            if (dst != NULL) {
                float gx = pen_x + x_off;
                float gy = baseline_y - y_off;
                long gx_26_6 = lroundf(gx * 64.0f);
                long gy_26_6 = lroundf(gy * 64.0f);
                long ix = gx_26_6 >> 6;
                long iy = gy_26_6 >> 6;
                FT_Pos sub_x = (FT_Pos)(gx_26_6 & 63);
                FT_Pos sub_y = (FT_Pos)(-(gy_26_6 & 63));

                if (FT_Load_Glyph(face, infos[g].codepoint, FT_LOAD_NO_BITMAP | FT_LOAD_TARGET_NORMAL) == 0) {
                    if (face->glyph->format == FT_GLYPH_FORMAT_OUTLINE) {
                        FT_Outline_Translate(&face->glyph->outline, sub_x, sub_y);
                        if (FT_Render_Glyph(face->glyph, FT_RENDER_MODE_NORMAL) == 0) {
                            FT_Bitmap* bm = &face->glyph->bitmap;
                            int bx0 = (int)ix + face->glyph->bitmap_left;
                            int by0 = (int)iy - face->glyph->bitmap_top;
                            for (unsigned int r = 0; r < bm->rows; ++r) {
                                int dy = by0 + (int)r;
                                if (dy < 0 || dy >= dst_h) continue;
                                const uint8_t* src_row = bm->buffer + (ptrdiff_t)r * bm->pitch;
                                uint8_t* dst_row = dst + (ptrdiff_t)dy * dst_stride;
                                for (unsigned int c = 0; c < bm->width; ++c) {
                                    int dx = bx0 + (int)c;
                                    if (dx < 0 || dx >= dst_w) continue;
                                    uint32_t sa = src_row[c];
                                    if (sa == 0) continue;
                                    uint32_t da = dst_row[dx];
                                    dst_row[dx] = (uint8_t)(sa + da - ((sa * da + 127u) / 255u));
                                }
                            }
                        }
                    }
                }
            }

            pen_x += x_adv;
        }
    }

    if (out_num_clusters) *out_num_clusters = cluster_count;
    return pen_x - start_x;
}

float lv_measure_text(
    LvShaper* shaper,
    const uint8_t* utf8,
    size_t len,
    int style,
    float size_px,
    float weight
) {
    return shape_or_render(shaper, utf8, len, style, size_px, weight, NULL, 0, 0, 0, 0.0f, 0.0f, NULL, 0, NULL);
}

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
) {
    return shape_or_render(
        shaper, utf8, len, style, size_px, weight,
        dst, dst_w, dst_h, dst_stride, start_x, baseline_y,
        out_clusters, max_clusters, out_num_clusters
    );
}

void lv_free_buf(void* ptr) {
    if (ptr) free(ptr);
}

uint8_t* lv_gb18030_to_utf8(const uint8_t* data, size_t len, size_t* out_len) {
    if (out_len) *out_len = 0;
    if (!data || len == 0) return NULL;
#ifdef _WIN32
    int wlen = MultiByteToWideChar(54936, 0, (const char*)data, (int)len, NULL, 0);
    if (wlen <= 0) wlen = MultiByteToWideChar(936, 0, (const char*)data, (int)len, NULL, 0);
    if (wlen <= 0) return NULL;
    wchar_t* wbuf = (wchar_t*)malloc((size_t)wlen * sizeof(wchar_t));
    if (!wbuf) return NULL;
    if (MultiByteToWideChar(54936, 0, (const char*)data, (int)len, wbuf, wlen) <= 0) {
        MultiByteToWideChar(936, 0, (const char*)data, (int)len, wbuf, wlen);
    }
    int ulen = WideCharToMultiByte(CP_UTF8, 0, wbuf, wlen, NULL, 0, NULL, NULL);
    if (ulen <= 0) {
        free(wbuf);
        return NULL;
    }
    uint8_t* ubuf = (uint8_t*)malloc((size_t)ulen + 1);
    if (!ubuf) {
        free(wbuf);
        return NULL;
    }
    WideCharToMultiByte(CP_UTF8, 0, wbuf, wlen, (char*)ubuf, ulen, NULL, NULL);
    ubuf[ulen] = 0;
    free(wbuf);
    if (out_len) *out_len = (size_t)ulen;
    return ubuf;
#else
    iconv_t cd = iconv_open("UTF-8", "GB18030");
    if (cd == (iconv_t)-1) return NULL;
    size_t cap = len * 4 + 16;
    uint8_t* out = (uint8_t*)malloc(cap);
    if (!out) {
        iconv_close(cd);
        return NULL;
    }
    char* in_ptr = (char*)data;
    size_t in_left = len;
    char* out_ptr = (char*)out;
    size_t out_left = cap;
    if (iconv(cd, &in_ptr, &in_left, &out_ptr, &out_left) == (size_t)-1) {
        free(out);
        iconv_close(cd);
        return NULL;
    }
    iconv_close(cd);
    if (out_len) *out_len = cap - out_left;
    return out;
#endif
}

typedef const OrtApiBase* (ORT_API_CALL *LvOrtGetApiBaseFn)(void);

#ifdef _WIN32
static wchar_t* utf8_to_wide(const char* s) {
    if (!s) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    wchar_t* w = (wchar_t*)malloc((size_t)n * sizeof(wchar_t));
    if (!w) return NULL;
    MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
    return w;
}
#endif

static int check_ort(const OrtApi* api, OrtStatus* status) {
    if (status != NULL) {
        api->ReleaseStatus(status);
        return -1;
    }
    return 0;
}

int lv_ort_run_mms(
    const char* ort_lib_path,
    const char* model_path,
    int num_threads,
    const float* samples,
    size_t num_samples,
    float** out_log_probs,
    size_t* out_frames,
    size_t* out_vocab
) {
    if (out_log_probs) *out_log_probs = NULL;
    if (out_frames) *out_frames = 0;
    if (out_vocab) *out_vocab = 0;
    if (!ort_lib_path || !model_path || !samples || num_samples == 0) return -1;

#ifdef _WIN32
    wchar_t* wlib = utf8_to_wide(ort_lib_path);
    if (!wlib) return -2;
    HMODULE handle = LoadLibraryW(wlib);
    free(wlib);
    if (!handle) return -2;
    LvOrtGetApiBaseFn get_base = (LvOrtGetApiBaseFn)(void*)GetProcAddress(handle, "OrtGetApiBase");
#else
    void* handle = dlopen(ort_lib_path, RTLD_LAZY | RTLD_LOCAL);
    if (!handle) return -2;
    LvOrtGetApiBaseFn get_base = (LvOrtGetApiBaseFn)dlsym(handle, "OrtGetApiBase");
#endif
    if (!get_base) {
#ifdef _WIN32
        FreeLibrary(handle);
#else
        dlclose(handle);
#endif
        return -3;
    }

    const OrtApiBase* base = get_base();
    const OrtApi* api = NULL;
    for (uint32_t ver = 17; ver >= 12; --ver) {
        api = base->GetApi(ver);
        if (api != NULL) break;
    }
    if (!api) {
#ifdef _WIN32
        FreeLibrary(handle);
#else
        dlclose(handle);
#endif
        return -3;
    }

    int rc = -4;
    OrtEnv* env = NULL;
    OrtSessionOptions* opts = NULL;
    OrtSession* session = NULL;
    OrtMemoryInfo* mem_info = NULL;
    float* padded = NULL;
    float* clip_buf = NULL;
    float* result_buf = NULL;

    if (check_ort(api, api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "lyricvideo", &env)) != 0) goto cleanup;
    if (check_ort(api, api->CreateSessionOptions(&opts)) != 0) goto cleanup;
    (void)check_ort(api, api->DisableTelemetryEvents(env));
    if (num_threads > 0) {
        (void)check_ort(api, api->SetIntraOpNumThreads(opts, num_threads));
    }

#ifdef _WIN32
    {
        wchar_t* wmodel = utf8_to_wide(model_path);
        if (!wmodel) goto cleanup;
        int s_ok = check_ort(api, api->CreateSession(env, wmodel, opts, &session));
        free(wmodel);
        if (s_ok != 0) goto cleanup;
    }
#else
    if (check_ort(api, api->CreateSession(env, model_path, opts, &session)) != 0) goto cleanup;
#endif

    if (check_ort(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mem_info)) != 0) goto cleanup;

    {
        size_t padded_len = num_samples + 16000;
        padded = (float*)calloc(padded_len, sizeof(float));
        clip_buf = (float*)malloc((192000 + 64000 + 400) * sizeof(float));
        if (!padded || !clip_buf) goto cleanup;
        memcpy(padded, samples, num_samples * sizeof(float));

        size_t est_frames = (num_samples + 319) / 320 + 64;
        size_t vocab_dim = 0;
        size_t total_frames = 0;

        const char* in_names[1] = { "input_values" };
        const char* out_names[1] = { "logits" };

        for (size_t start = 0; start < num_samples; start += 192000) {
            size_t end = (start + 192000 < num_samples) ? (start + 192000) : num_samples;
            size_t left = (start > 32000) ? (start - 32000) : 0;
            size_t right = (end + 32000 < padded_len) ? (end + 32000) : padded_len;
            size_t clip_len = right - left;
            size_t tensor_len = clip_len + 400;

            double sum = 0.0;
            for (size_t i = 0; i < clip_len; ++i) sum += (double)padded[left + i];
            double mean = sum / (double)clip_len;
            double var_sum = 0.0;
            for (size_t i = 0; i < clip_len; ++i) {
                double d = (double)padded[left + i] - mean;
                var_sum += d * d;
            }
            float inv_std = (float)(1.0 / sqrt(var_sum / (double)clip_len + 1e-7));
            for (size_t i = 0; i < clip_len; ++i) {
                clip_buf[i] = (float)((double)padded[left + i] - mean) * inv_std;
            }
            memset(clip_buf + clip_len, 0, 400 * sizeof(float));

            int64_t in_shape[2] = { 1, (int64_t)tensor_len };
            OrtValue* in_val = NULL;
            OrtValue* out_val = NULL;
            if (check_ort(api, api->CreateTensorWithDataAsOrtValue(
                    mem_info, clip_buf, tensor_len * sizeof(float),
                    in_shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_val)) != 0) {
                goto cleanup;
            }

            int run_ok = check_ort(api, api->Run(session, NULL, in_names, (const OrtValue* const*)&in_val, 1, out_names, 1, &out_val));
            api->ReleaseValue(in_val);
            if (run_ok != 0 || !out_val) {
                if (out_val) api->ReleaseValue(out_val);
                goto cleanup;
            }

            OrtTensorTypeAndShapeInfo* info = NULL;
            if (check_ort(api, api->GetTensorTypeAndShape(out_val, &info)) != 0) {
                api->ReleaseValue(out_val);
                goto cleanup;
            }
            size_t ndims = 0;
            int64_t dims[4] = {0, 0, 0, 0};
            (void)check_ort(api, api->GetDimensionsCount(info, &ndims));
            if (ndims >= 3 && ndims <= 4) {
                (void)check_ort(api, api->GetDimensions(info, dims, ndims));
            }
            api->ReleaseTensorTypeAndShapeInfo(info);

            size_t t_out = (ndims >= 3 && dims[1] > 0) ? (size_t)dims[1] : 0;
            size_t v_out = (ndims >= 3 && dims[2] > 0) ? (size_t)dims[2] : 0;
            float* logits = NULL;
            if (t_out == 0 || v_out == 0 || check_ort(api, api->GetTensorMutableData(out_val, (void**)&logits)) != 0) {
                api->ReleaseValue(out_val);
                goto cleanup;
            }

            if (vocab_dim == 0) {
                vocab_dim = v_out;
                result_buf = (float*)malloc(est_frames * vocab_dim * sizeof(float));
                if (!result_buf) {
                    api->ReleaseValue(out_val);
                    goto cleanup;
                }
            } else if (v_out != vocab_dim) {
                api->ReleaseValue(out_val);
                goto cleanup;
            }

            size_t f0 = (start - left) / 320;
            size_t f1 = (end - left + 319) / 320;
            if (f0 > t_out) f0 = t_out;
            if (f1 > t_out) f1 = t_out;

            if (total_frames + (f1 - f0) > est_frames) {
                est_frames = (total_frames + (f1 - f0)) * 2;
                float* grown = (float*)realloc(result_buf, est_frames * vocab_dim * sizeof(float));
                if (!grown) {
                    api->ReleaseValue(out_val);
                    goto cleanup;
                }
                result_buf = grown;
            }

            for (size_t f = f0; f < f1; ++f) {
                const float* row = logits + f * vocab_dim;
                float* dst = result_buf + total_frames * vocab_dim;
                float mx = row[0];
                for (size_t v = 1; v < vocab_dim; ++v) {
                    if (row[v] > mx) mx = row[v];
                }
                double sum_exp = 0.0;
                for (size_t v = 0; v < vocab_dim; ++v) {
                    sum_exp += exp((double)(row[v] - mx));
                }
                float lse = mx + (float)log(sum_exp);
                for (size_t v = 0; v < vocab_dim; ++v) {
                    dst[v] = row[v] - lse;
                }
                total_frames += 1;
            }

            api->ReleaseValue(out_val);
        }

        *out_log_probs = result_buf;
        *out_frames = total_frames;
        *out_vocab = vocab_dim;
        result_buf = NULL;
        rc = 0;
    }

cleanup:
    if (result_buf) free(result_buf);
    if (clip_buf) free(clip_buf);
    if (padded) free(padded);
    if (mem_info) api->ReleaseMemoryInfo(mem_info);
    if (session) api->ReleaseSession(session);
    if (opts) api->ReleaseSessionOptions(opts);
    if (env) api->ReleaseEnv(env);
#ifdef _WIN32
    FreeLibrary(handle);
#else
    dlclose(handle);
#endif
    return rc;
}
