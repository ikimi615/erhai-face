#define __STDC_WANT_LIB_EXT1__ 1

#include "ort_shim.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/types.h>
#include <time.h>

#ifdef __APPLE__
#include <sys/ptrace.h>
#endif

#include <onnxruntime_c_api.h>

#define YUNET_SIZE 640
#define REC_SIZE 112
#define FAS_SIZE 128
#define FAS_EXPANSION 1.5f

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

struct ErhaiOrtEngine {
    const OrtApi *ort;
    OrtEnv *env;
    OrtSession *yunet_sess;
    OrtSession *rec_sess;
    OrtSession *fas_sess;
    OrtMemoryInfo *mem_info;
    char *yunet_in_name;
    char *yunet_out_names[12];
    size_t yunet_out_count;
    char *rec_in_name;
    char *rec_out_name;
    char *fas_in_name;
    char *fas_out_name;
    int rec_norm_mode;
    int emb_dim;
    float *yunet_buf;   /* 1 * 3 * 640 * 640 BGR float [0..255] */
    float *rec_buf;     /* 1 * 3 * 112 * 112 RGB float ([-1..1] or [0..255]) */
    float *fas_buf;     /* 1 * 3 * 128 * 128 RGB float [0..1] */
    pthread_mutex_t mu;
};

/* ---------- Process & Secret Memory Hardening ---------- */

void erhai_secure_zero(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
#if defined(__APPLE__) || defined(__STDC_LIB_EXT1__)
    (void)memset_s(ptr, len, 0, len);
#else
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) {
        *p++ = 0;
    }
#endif
}

uint8_t *erhai_secret_alloc(size_t len, int *out_locked) {
    if (out_locked) *out_locked = 0;
    size_t alloc_len = len > 0 ? len : 1;
    uint8_t *buf = (uint8_t *)calloc(1, alloc_len);
    if (!buf) return NULL;
    if (mlock(buf, alloc_len) == 0) {
        if (out_locked) *out_locked = 1;
    }
    return buf;
}

void erhai_secret_free(uint8_t *ptr, size_t len, int was_locked) {
    if (!ptr) return;
    size_t alloc_len = len > 0 ? len : 1;
    erhai_secure_zero(ptr, alloc_len);
    if (was_locked) {
        (void)munlock(ptr, alloc_len);
    }
    free(ptr);
}

void erhai_harden_process(int deny_debugger_attach) {
    struct rlimit rl;
    rl.rlim_cur = 0;
    rl.rlim_max = 0;
    (void)setrlimit(RLIMIT_CORE, &rl);
#ifdef __APPLE__
    if (deny_debugger_attach) {
#ifdef PT_DENY_ATTACH
        (void)ptrace(PT_DENY_ATTACH, 0, 0, 0);
#else
        (void)ptrace(31, 0, 0, 0);
#endif
    }
#else
    (void)deny_debugger_attach;
#endif
}

/* ---------- Timing & Color Helpers ---------- */

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

/* OpenCV BORDER_REFLECT_101 coordinate reflection for out-of-bounds FAS padding */
static inline int reflect101(int idx, int limit) {
    if (limit <= 1) return 0;
    while (idx < 0 || idx >= limit) {
        if (idx < 0) idx = -idx;
        if (idx >= limit) idx = 2 * limit - 2 - idx;
    }
    return idx;
}

/* BT.709 video-range YCbCr -> RGB [0..255] */
static inline void ycbcr_to_rgb(uint8_t yv, uint8_t cb, uint8_t cr, float *r, float *g, float *b) {
    float yf = 1.16438356f * ((float)yv - 16.0f);
    float cbf = (float)cb - 128.0f;
    float crf = (float)cr - 128.0f;
    *r = clampf(yf + 1.79274107f * crf, 0.0f, 255.0f);
    *g = clampf(yf - 0.21324861f * cbf - 0.53290933f * crf, 0.0f, 255.0f);
    *b = clampf(yf + 2.11240179f * cbf, 0.0f, 255.0f);
}

static void set_err(char *buf, size_t len, const char *msg) {
    if (buf && len > 0) {
        snprintf(buf, len, "%s", msg);
    }
}

/* ---------- Engine Lifecycle ---------- */

ErhaiOrtEngine *erhai_ort_create(const char *yunet_path,
                                 const char *rec_path,
                                 int rec_norm_mode,
                                 const char *fas_path,
                                 int num_threads,
                                 char *err_buf,
                                 size_t err_len) {
    const OrtApi *ort = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!ort) {
        set_err(err_buf, err_len, "OrtGetApi returned NULL");
        return NULL;
    }
    ErhaiOrtEngine *eng = (ErhaiOrtEngine *)calloc(1, sizeof(ErhaiOrtEngine));
    if (!eng) {
        set_err(err_buf, err_len, "out of memory");
        return NULL;
    }
    eng->ort = ort;
    eng->rec_norm_mode = rec_norm_mode;
    pthread_mutex_init(&eng->mu, NULL);

    OrtStatus *st = ort->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "erhai-face", &eng->env);
    if (st) {
        set_err(err_buf, err_len, ort->GetErrorMessage(st));
        ort->ReleaseStatus(st);
        erhai_ort_destroy(eng);
        return NULL;
    }

    OrtSessionOptions *opts = NULL;
    st = ort->CreateSessionOptions(&opts);
    if (st) goto ort_fail;
    int t = num_threads > 0 ? num_threads : 4;
    st = ort->SetIntraOpNumThreads(opts, t);
    if (st) goto ort_fail;
    st = ort->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL);
    if (st) goto ort_fail;

    st = ort->CreateSession(eng->env, yunet_path, opts, &eng->yunet_sess);
    if (st) goto ort_fail;
    st = ort->CreateSession(eng->env, rec_path, opts, &eng->rec_sess);
    if (st) goto ort_fail;

    if (fas_path && fas_path[0] != '\0') {
        OrtStatus *fas_st = ort->CreateSession(eng->env, fas_path, opts, &eng->fas_sess);
        if (fas_st) {
            /* Graceful degradation if optional anti-spoofing model fails to load */
            ort->ReleaseStatus(fas_st);
            eng->fas_sess = NULL;
        }
    }

    ort->ReleaseSessionOptions(opts);
    opts = NULL;

    st = ort->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &eng->mem_info);
    if (st) goto ort_fail;

    OrtAllocator *alloc = NULL;
    st = ort->GetAllocatorWithDefaultOptions(&alloc);
    if (st) goto ort_fail;

    st = ort->SessionGetInputName(eng->yunet_sess, 0, alloc, &eng->yunet_in_name);
    if (st) goto ort_fail;
    st = ort->SessionGetOutputCount(eng->yunet_sess, &eng->yunet_out_count);
    if (st) goto ort_fail;
    if (eng->yunet_out_count != 12) {
        set_err(err_buf, err_len, "unexpected YuNet output count (expected 12)");
        erhai_ort_destroy(eng);
        return NULL;
    }
    for (size_t i = 0; i < 12; i++) {
        st = ort->SessionGetOutputName(eng->yunet_sess, i, alloc, &eng->yunet_out_names[i]);
        if (st) goto ort_fail;
    }

    st = ort->SessionGetInputName(eng->rec_sess, 0, alloc, &eng->rec_in_name);
    if (st) goto ort_fail;
    st = ort->SessionGetOutputName(eng->rec_sess, 0, alloc, &eng->rec_out_name);
    if (st) goto ort_fail;

    if (eng->fas_sess) {
        OrtStatus *s1 = ort->SessionGetInputName(eng->fas_sess, 0, alloc, &eng->fas_in_name);
        OrtStatus *s2 = s1 ? NULL : ort->SessionGetOutputName(eng->fas_sess, 0, alloc, &eng->fas_out_name);
        if (s1 || s2) {
            if (s1) ort->ReleaseStatus(s1);
            if (s2) ort->ReleaseStatus(s2);
            if (eng->fas_in_name) { (void)ort->AllocatorFree(alloc, eng->fas_in_name); eng->fas_in_name = NULL; }
            if (eng->fas_out_name) { (void)ort->AllocatorFree(alloc, eng->fas_out_name); eng->fas_out_name = NULL; }
            ort->ReleaseSession(eng->fas_sess);
            eng->fas_sess = NULL;
        }
    }

    eng->yunet_buf = (float *)calloc((size_t)3 * YUNET_SIZE * YUNET_SIZE, sizeof(float));
    eng->rec_buf = (float *)calloc((size_t)3 * REC_SIZE * REC_SIZE, sizeof(float));
    if (eng->fas_sess) {
        eng->fas_buf = (float *)calloc((size_t)3 * FAS_SIZE * FAS_SIZE, sizeof(float));
    }
    if (!eng->yunet_buf || !eng->rec_buf || (eng->fas_sess && !eng->fas_buf)) {
        set_err(err_buf, err_len, "out of memory allocating tensor buffers");
        erhai_ort_destroy(eng);
        return NULL;
    }

    /* Warm-up YuNet so first wake has zero graph allocation lag */
    {
        int64_t yn_dims[4] = {1, 3, YUNET_SIZE, YUNET_SIZE};
        OrtValue *yn_in = NULL;
        if (!ort->CreateTensorWithDataAsOrtValue(eng->mem_info, eng->yunet_buf,
                (size_t)3 * YUNET_SIZE * YUNET_SIZE * sizeof(float), yn_dims, 4,
                ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &yn_in)) {
            const char *in_names[] = {eng->yunet_in_name};
            OrtValue *outs[12] = {0};
            OrtStatus *run_st = ort->Run(eng->yunet_sess, NULL, in_names,
                (const OrtValue *const *)&yn_in, 1,
                (const char *const *)eng->yunet_out_names, 12, outs);
            if (run_st) {
                ort->ReleaseStatus(run_st);
            } else {
                for (size_t i = 0; i < 12; i++) {
                    if (outs[i]) ort->ReleaseValue(outs[i]);
                }
            }
            ort->ReleaseValue(yn_in);
        }
    }

    /* Warm-up recognizer and dynamically introspect concrete output embedding dimension */
    {
        int64_t rec_dims[4] = {1, 3, REC_SIZE, REC_SIZE};
        OrtValue *rec_in = NULL;
        st = ort->CreateTensorWithDataAsOrtValue(eng->mem_info, eng->rec_buf,
                (size_t)3 * REC_SIZE * REC_SIZE * sizeof(float), rec_dims, 4,
                ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &rec_in);
        if (st) goto ort_fail;

        const char *in_names[] = {eng->rec_in_name};
        const char *out_names[] = {eng->rec_out_name};
        OrtValue *out_v = NULL;
        st = ort->Run(eng->rec_sess, NULL, in_names, (const OrtValue *const *)&rec_in, 1,
                      out_names, 1, &out_v);
        ort->ReleaseValue(rec_in);
        if (st) goto ort_fail;

        OrtTensorTypeAndShapeInfo *tinfo = NULL;
        size_t elem_cnt = 0;
        st = ort->GetTensorTypeAndShape(out_v, &tinfo);
        if (!st && tinfo) {
            st = ort->GetTensorShapeElementCount(tinfo, &elem_cnt);
            ort->ReleaseTensorTypeAndShapeInfo(tinfo);
        }
        ort->ReleaseValue(out_v);
        if (st) goto ort_fail;

        if (elem_cnt < 64 || elem_cnt > ERHAI_MAX_EMB_DIM) {
            set_err(err_buf, err_len, "unsupported recognizer output embedding dimension");
            erhai_ort_destroy(eng);
            return NULL;
        }
        eng->emb_dim = (int)elem_cnt;
    }

    /* Warm-up optional MiniFASNetV2 anti-spoofing session and verify 2-logit output */
    if (eng->fas_sess) {
        int64_t fas_dims[4] = {1, 3, FAS_SIZE, FAS_SIZE};
        OrtValue *fas_in = NULL;
        OrtStatus *fs = ort->CreateTensorWithDataAsOrtValue(eng->mem_info, eng->fas_buf,
                (size_t)3 * FAS_SIZE * FAS_SIZE * sizeof(float), fas_dims, 4,
                ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &fas_in);
        if (!fs && fas_in) {
            const char *in_names[] = {eng->fas_in_name};
            const char *out_names[] = {eng->fas_out_name};
            OrtValue *out_v = NULL;
            fs = ort->Run(eng->fas_sess, NULL, in_names, (const OrtValue *const *)&fas_in, 1,
                          out_names, 1, &out_v);
            ort->ReleaseValue(fas_in);
            size_t fas_elems = 0;
            if (!fs && out_v) {
                OrtTensorTypeAndShapeInfo *tinfo = NULL;
                if (!ort->GetTensorTypeAndShape(out_v, &tinfo) && tinfo) {
                    (void)ort->GetTensorShapeElementCount(tinfo, &fas_elems);
                    ort->ReleaseTensorTypeAndShapeInfo(tinfo);
                }
                ort->ReleaseValue(out_v);
            }
            if (fs || fas_elems != 2) {
                if (fs) ort->ReleaseStatus(fs);
                ort->ReleaseSession(eng->fas_sess);
                eng->fas_sess = NULL;
            }
        } else if (fs) {
            ort->ReleaseStatus(fs);
            ort->ReleaseSession(eng->fas_sess);
            eng->fas_sess = NULL;
        }
    }

    return eng;

ort_fail:
    if (st) {
        set_err(err_buf, err_len, ort->GetErrorMessage(st));
        ort->ReleaseStatus(st);
    }
    if (opts) ort->ReleaseSessionOptions(opts);
    erhai_ort_destroy(eng);
    return NULL;
}

void erhai_ort_destroy(ErhaiOrtEngine *eng) {
    if (!eng) return;
    const OrtApi *ort = eng->ort;
    OrtAllocator *alloc = NULL;
    if (ort) (void)ort->GetAllocatorWithDefaultOptions(&alloc);
    if (eng->yunet_in_name && alloc) (void)ort->AllocatorFree(alloc, eng->yunet_in_name);
    for (size_t i = 0; i < 12; i++) {
        if (eng->yunet_out_names[i] && alloc) (void)ort->AllocatorFree(alloc, eng->yunet_out_names[i]);
    }
    if (eng->rec_in_name && alloc) (void)ort->AllocatorFree(alloc, eng->rec_in_name);
    if (eng->rec_out_name && alloc) (void)ort->AllocatorFree(alloc, eng->rec_out_name);
    if (eng->fas_in_name && alloc) (void)ort->AllocatorFree(alloc, eng->fas_in_name);
    if (eng->fas_out_name && alloc) (void)ort->AllocatorFree(alloc, eng->fas_out_name);
    if (eng->mem_info) ort->ReleaseMemoryInfo(eng->mem_info);
    if (eng->fas_sess) ort->ReleaseSession(eng->fas_sess);
    if (eng->rec_sess) ort->ReleaseSession(eng->rec_sess);
    if (eng->yunet_sess) ort->ReleaseSession(eng->yunet_sess);
    if (eng->env) ort->ReleaseEnv(eng->env);
    free(eng->yunet_buf);
    free(eng->rec_buf);
    free(eng->fas_buf);
    pthread_mutex_destroy(&eng->mu);
    free(eng);
}

int erhai_ort_embedding_dim(const ErhaiOrtEngine *eng) {
    return eng ? eng->emb_dim : 0;
}

int erhai_ort_has_fas(const ErhaiOrtEngine *eng) {
    return (eng && eng->fas_sess != NULL) ? 1 : 0;
}

/* ---------- 5-Point Facial Topology & Alignment ---------- */

/* Validate that YuNet's 5 landmarks form an anatomically plausible face:
 *   kps[0,1]: viewer-left eye, kps[2,3]: viewer-right eye,
 *   kps[4,5]: nose tip, kps[6,7]: viewer-left mouth, kps[8,9]: viewer-right mouth. */
static int validate_landmarks_5pt(const ErhaiOrtResult *res, int orig_w, int orig_h,
                                  float *out_yaw_deg, float *out_roll_deg) {
    float lx = res->kps[0], ly = res->kps[1];
    float rx = res->kps[2], ry = res->kps[3];
    float nx = res->kps[4], ny = res->kps[5];
    float mlx = res->kps[6], mly = res->kps[7];
    float mrx = res->kps[8], mry = res->kps[9];

    float bw_px = res->w * (float)orig_w;
    float bh_px = res->h * (float)orig_h;
    if (bw_px < 16.0f || bh_px < 16.0f) return 0;

    float edx = rx - lx;
    float edy = ry - ly;
    float eye_dist = hypotf(edx, edy);
    if (eye_dist < 0.16f * bw_px || eye_dist > 0.90f * bw_px) {
        return 0;
    }

    float roll_rad = atan2f(edy, edx);
    if (out_roll_deg) {
        *out_roll_deg = roll_rad * (float)(180.0 / M_PI);
    }
    /* Reject upside-down or extreme >50 deg roll spikes */
    if (fabsf(roll_rad) > 0.873f) {
        return 0;
    }

    /* Unit basis along eye-line (ux, uy) and downward face axis (vx, vy) */
    float ux = edx / eye_dist;
    float uy = edy / eye_dist;
    float vx = -uy;
    float vy = ux;

    float eye_mx = 0.5f * (lx + rx);
    float eye_my = 0.5f * (ly + ry);
    float mouth_mx = 0.5f * (mlx + mrx);
    float mouth_my = 0.5f * (mly + mry);

    float nose_u = (nx - eye_mx) * ux + (ny - eye_my) * uy;
    float nose_v = (nx - eye_mx) * vx + (ny - eye_my) * vy;
    float mouth_v = (mouth_mx - eye_mx) * vx + (mouth_my - eye_my) * vy;
    float mouth_w = (mrx - mlx) * ux + (mry - mly) * uy;

    /* Nose must sit below eye line, mouth must sit below nose, mouth corners properly ordered */
    if (nose_v < 0.08f * eye_dist || nose_v > 1.80f * eye_dist) {
        return 0;
    }
    if (mouth_v < nose_v + 0.06f * eye_dist || mouth_v > 2.60f * eye_dist) {
        return 0;
    }
    if (mouth_w < 0.15f * eye_dist) {
        return 0;
    }

    if (out_yaw_deg) {
        float asym = clampf(nose_u / (0.5f * eye_dist), -1.2f, 1.2f);
        *out_yaw_deg = asym * 45.0f;
    }
    return 1;
}

/* Closed-form 2D similarity transform (Umeyama 4-DOF: s*R*dst + t = src)
 * maps canonical 112x112 ArcFace/SFace destination points -> original image points
 * so we can inverse-sample directly from the full-res camera buffer. */
static int compute_dst_to_src_similarity(const float src_pts[10], float *a, float *b, float *tx, float *ty) {
    static const float dst[5][2] = {
        {38.2946f, 51.6963f},
        {73.5318f, 51.5014f},
        {56.0252f, 71.7366f},
        {41.5493f, 92.3655f},
        {70.7299f, 92.2041f}
    };

    float dm_x = 0, dm_y = 0, sm_x = 0, sm_y = 0;
    for (int i = 0; i < 5; i++) {
        dm_x += dst[i][0]; dm_y += dst[i][1];
        sm_x += src_pts[2 * i]; sm_y += src_pts[2 * i + 1];
    }
    dm_x /= 5.0f; dm_y /= 5.0f;
    sm_x /= 5.0f; sm_y /= 5.0f;

    float num_a = 0, num_b = 0, den = 0;
    for (int i = 0; i < 5; i++) {
        float dx = dst[i][0] - dm_x;
        float dy = dst[i][1] - dm_y;
        float sx = src_pts[2 * i] - sm_x;
        float sy = src_pts[2 * i + 1] - sm_y;
        num_a += dx * sx + dy * sy;
        num_b += dx * sy - dy * sx;
        den += dx * dx + dy * dy;
    }
    if (den < 1e-6f) return 0;
    *a = num_a / den;
    *b = num_b / den;
    *tx = sm_x - (*a * dm_x - *b * dm_y);
    *ty = sm_y - (*b * dm_x + *a * dm_y);
    return 1;
}

/* ---------- Inference Passes ---------- */

static int run_yunet_best_face(ErhaiOrtEngine *eng, float scale, int orig_w, int orig_h,
                               float score_thr, ErhaiOrtResult *out) {
    const OrtApi *ort = eng->ort;
    int64_t dims[4] = {1, 3, YUNET_SIZE, YUNET_SIZE};
    OrtValue *in_val = NULL;
    OrtStatus *st = ort->CreateTensorWithDataAsOrtValue(
        eng->mem_info, eng->yunet_buf, (size_t)3 * YUNET_SIZE * YUNET_SIZE * sizeof(float),
        dims, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    const char *in_names[] = {eng->yunet_in_name};
    OrtValue *outs[12] = {0};
    st = ort->Run(eng->yunet_sess, NULL, in_names, (const OrtValue *const *)&in_val, 1,
                  (const char *const *)eng->yunet_out_names, 12, outs);
    ort->ReleaseValue(in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    static const int strides[3] = {8, 16, 32};
    float best_metric = 0.0f;
    int found = 0;

    for (int s = 0; s < 3; s++) {
        int stride = strides[s];
        int grid = YUNET_SIZE / stride;
        float *cls_p = NULL, *obj_p = NULL, *bbox_p = NULL, *kps_p = NULL;
        OrtStatus *s0 = ort->GetTensorMutableData(outs[s], (void **)&cls_p);
        OrtStatus *s1 = ort->GetTensorMutableData(outs[s + 3], (void **)&obj_p);
        OrtStatus *s2 = ort->GetTensorMutableData(outs[s + 6], (void **)&bbox_p);
        OrtStatus *s3 = ort->GetTensorMutableData(outs[s + 9], (void **)&kps_p);
        if (s0 || s1 || s2 || s3 || !cls_p || !obj_p || !bbox_p || !kps_p) {
            if (s0) ort->ReleaseStatus(s0);
            if (s1) ort->ReleaseStatus(s1);
            if (s2) ort->ReleaseStatus(s2);
            if (s3) ort->ReleaseStatus(s3);
            continue;
        }

        for (int r = 0; r < grid; r++) {
            for (int c = 0; c < grid; c++) {
                int idx = r * grid + c;
                float cls = clampf(cls_p[idx], 0.0f, 1.0f);
                float obj = clampf(obj_p[idx], 0.0f, 1.0f);
                float score = sqrtf(cls * obj);
                if (score < score_thr) continue;

                const float *bb = bbox_p + idx * 4;
                float cx = ((float)c + bb[0]) * (float)stride;
                float cy = ((float)r + bb[1]) * (float)stride;
                float bw = expf(bb[2]) * (float)stride;
                float bh = expf(bb[3]) * (float)stride;
                float area = bw * bh;
                /* Prefer largest confident face (matches tablet single-user unlock) */
                float metric = area * score;
                if (metric > best_metric) {
                    best_metric = metric;
                    found = 1;
                    out->found = 1;
                    out->score = score;
                    float ox = (cx - bw * 0.5f) / scale;
                    float oy = (cy - bh * 0.5f) / scale;
                    float ow = bw / scale;
                    float oh = bh / scale;
                    out->x = ox / (float)orig_w;
                    out->y = oy / (float)orig_h;
                    out->w = ow / (float)orig_w;
                    out->h = oh / (float)orig_h;
                    const float *kp = kps_p + idx * 10;
                    for (int k = 0; k < 5; k++) {
                        out->kps[2 * k]     = ((float)c + kp[2 * k])     * (float)stride / scale;
                        out->kps[2 * k + 1] = ((float)r + kp[2 * k + 1]) * (float)stride / scale;
                    }
                }
            }
        }
    }

    for (size_t i = 0; i < 12; i++) {
        if (outs[i]) ort->ReleaseValue(outs[i]);
    }
    return found ? 1 : 0;
}

static int run_fas_liveness(ErhaiOrtEngine *eng, float *out_prob) {
    if (!eng->fas_sess || !eng->fas_buf) return -1;
    const OrtApi *ort = eng->ort;
    int64_t dims[4] = {1, 3, FAS_SIZE, FAS_SIZE};
    OrtValue *in_val = NULL;
    OrtStatus *st = ort->CreateTensorWithDataAsOrtValue(
        eng->mem_info, eng->fas_buf, (size_t)3 * FAS_SIZE * FAS_SIZE * sizeof(float),
        dims, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    const char *in_names[] = {eng->fas_in_name};
    const char *out_names[] = {eng->fas_out_name};
    OrtValue *out_val = NULL;
    st = ort->Run(eng->fas_sess, NULL, in_names, (const OrtValue *const *)&in_val, 1,
                  out_names, 1, &out_val);
    ort->ReleaseValue(in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    float *logits = NULL;
    st = ort->GetTensorMutableData(out_val, (void **)&logits);
    if (st || !logits) {
        if (st) ort->ReleaseStatus(st);
        ort->ReleaseValue(out_val);
        return -1;
    }

    /* MiniFASNetV2 outputs [real_logit, spoof_logit] */
    float diff = clampf(logits[1] - logits[0], -40.0f, 40.0f);
    *out_prob = 1.0f / (1.0f + expf(diff));
    ort->ReleaseValue(out_val);
    return 0;
}

static int run_rec_embedding(ErhaiOrtEngine *eng, float out_emb[ERHAI_MAX_EMB_DIM], int *out_dim) {
    const OrtApi *ort = eng->ort;
    int64_t dims[4] = {1, 3, REC_SIZE, REC_SIZE};
    OrtValue *in_val = NULL;
    OrtStatus *st = ort->CreateTensorWithDataAsOrtValue(
        eng->mem_info, eng->rec_buf, (size_t)3 * REC_SIZE * REC_SIZE * sizeof(float),
        dims, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    const char *in_names[] = {eng->rec_in_name};
    const char *out_names[] = {eng->rec_out_name};
    OrtValue *out_val = NULL;
    st = ort->Run(eng->rec_sess, NULL, in_names, (const OrtValue *const *)&in_val, 1, out_names, 1, &out_val);
    ort->ReleaseValue(in_val);
    if (st) { ort->ReleaseStatus(st); return -1; }

    float *raw = NULL;
    st = ort->GetTensorMutableData(out_val, (void **)&raw);
    if (st || !raw) {
        if (st) ort->ReleaseStatus(st);
        ort->ReleaseValue(out_val);
        return -1;
    }

    int dim = eng->emb_dim;
    float sum_sq = 0.0f;
    for (int i = 0; i < dim; i++) {
        out_emb[i] = raw[i];
        sum_sq += raw[i] * raw[i];
    }
    ort->ReleaseValue(out_val);

    float norm = sqrtf(sum_sq);
    if (norm > 1e-6f) {
        float inv = 1.0f / norm;
        for (int i = 0; i < dim; i++) out_emb[i] *= inv;
    }
    if (out_dim) *out_dim = dim;
    return 0;
}

static inline float normalize_rec_pixel(float v, int mode) {
    return (mode == ERHAI_NORM_RAW255) ? v : ((v - 127.5f) / 127.5f);
}

/* ---------- End-to-End Extraction Pipelines ---------- */

int erhai_ort_extract_nv12(ErhaiOrtEngine *eng,
                           const uint8_t *y_plane, int y_stride,
                           const uint8_t *uv_plane, int uv_stride,
                           int width, int height,
                           float score_threshold,
                           int run_fas,
                           float min_liveness,
                           ErhaiOrtResult *out) {
    if (!eng || !y_plane || !uv_plane || !out || width <= 0 || height <= 0) return -1;
    memset(out, 0, sizeof(*out));
    out->liveness_score = 1.0f;
    pthread_mutex_lock(&eng->mu);

    double t0 = now_ms();
    float scale_x = (float)YUNET_SIZE / (float)width;
    float scale_y = (float)YUNET_SIZE / (float)height;
    float scale = scale_x < scale_y ? scale_x : scale_y;
    int dst_w = (int)lrintf((float)width * scale);
    int dst_h = (int)lrintf((float)height * scale);
    if (dst_w > YUNET_SIZE) dst_w = YUNET_SIZE;
    if (dst_h > YUNET_SIZE) dst_h = YUNET_SIZE;

    size_t plane_sz = (size_t)YUNET_SIZE * YUNET_SIZE;
    memset(eng->yunet_buf, 0, plane_sz * 3 * sizeof(float));
    float *ch_b = eng->yunet_buf;
    float *ch_g = eng->yunet_buf + plane_sz;
    float *ch_r = eng->yunet_buf + plane_sz * 2;

    float inv_scale = 1.0f / scale;
    for (int dy = 0; dy < dst_h; dy++) {
        int sy = (int)((float)dy * inv_scale);
        if (sy >= height) sy = height - 1;
        const uint8_t *y_row = y_plane + (size_t)sy * y_stride;
        const uint8_t *uv_row = uv_plane + (size_t)(sy >> 1) * uv_stride;
        size_t row_off = (size_t)dy * YUNET_SIZE;
        for (int dx = 0; dx < dst_w; dx++) {
            int sx = (int)((float)dx * inv_scale);
            if (sx >= width) sx = width - 1;
            int uvx = (sx >> 1) << 1;
            float r, g, b;
            ycbcr_to_rgb(y_row[sx], uv_row[uvx], uv_row[uvx + 1], &r, &g, &b);
            ch_b[row_off + dx] = b;
            ch_g[row_off + dx] = g;
            ch_r[row_off + dx] = r;
        }
    }

    int det = run_yunet_best_face(eng, scale, width, height, score_threshold, out);
    double t1 = now_ms();
    out->det_ms = (int)(t1 - t0);
    if (det <= 0) {
        pthread_mutex_unlock(&eng->mu);
        return det;
    }

    out->has_eyes = validate_landmarks_5pt(out, width, height, &out->yaw_deg, &out->roll_deg);

    float a, b, tx, ty;
    if (!compute_dst_to_src_similarity(out->kps, &a, &b, &tx, &ty)) {
        out->found = 0;
        pthread_mutex_unlock(&eng->mu);
        return 0;
    }

    /* Sample aligned 112x112 RGB directly from NV12 Y/UV planes */
    size_t mp = (size_t)REC_SIZE * REC_SIZE;
    float *mr = eng->rec_buf;
    float *mg = eng->rec_buf + mp;
    float *mb = eng->rec_buf + mp * 2;
    float oob_val = normalize_rec_pixel(0.0f, eng->rec_norm_mode);
    double sum_lum = 0.0;

    for (int dy = 0; dy < REC_SIZE; dy++) {
        size_t roff = (size_t)dy * REC_SIZE;
        for (int dx = 0; dx < REC_SIZE; dx++) {
            float fx = a * (float)dx - b * (float)dy + tx;
            float fy = b * (float)dx + a * (float)dy + ty;
            int ix = (int)floorf(fx);
            int iy = (int)floorf(fy);
            if (ix < 0 || iy < 0 || ix >= width || iy >= height) {
                mr[roff + dx] = oob_val;
                mg[roff + dx] = oob_val;
                mb[roff + dx] = oob_val;
                continue;
            }
            int ix1 = ix + 1 < width ? ix + 1 : ix;
            int iy1 = iy + 1 < height ? iy + 1 : iy;
            float wx = fx - (float)ix;
            float wy = fy - (float)iy;
            float y00 = y_plane[(size_t)iy * y_stride + ix];
            float y01 = y_plane[(size_t)iy * y_stride + ix1];
            float y10 = y_plane[(size_t)iy1 * y_stride + ix];
            float y11 = y_plane[(size_t)iy1 * y_stride + ix1];
            float yv = (y00 * (1.0f - wx) + y01 * wx) * (1.0f - wy)
                     + (y10 * (1.0f - wx) + y11 * wx) * wy;
            int uvx = (ix >> 1) << 1;
            const uint8_t *uvr = uv_plane + (size_t)(iy >> 1) * uv_stride;
            float r, g, bl;
            ycbcr_to_rgb((uint8_t)clampf(yv, 0.0f, 255.0f), uvr[uvx], uvr[uvx + 1], &r, &g, &bl);
            sum_lum += (0.299 * r + 0.587 * g + 0.114 * bl) / 255.0;
            mr[roff + dx] = normalize_rec_pixel(r, eng->rec_norm_mode);
            mg[roff + dx] = normalize_rec_pixel(g, eng->rec_norm_mode);
            mb[roff + dx] = normalize_rec_pixel(bl, eng->rec_norm_mode);
        }
    }
    out->brightness = (float)(sum_lum / (double)mp);

    double t_fas0 = now_ms();
    if (run_fas && eng->fas_sess && eng->fas_buf) {
        float bx = out->x * (float)width;
        float by = out->y * (float)height;
        float bw = out->w * (float)width;
        float bh = out->h * (float)height;
        float max_dim = bw > bh ? bw : bh;
        float crop_sz = max_dim * FAS_EXPANSION;
        if (crop_sz >= 8.0f) {
            float cx = bx + bw * 0.5f;
            float cy = by + bh * 0.5f;
            float x0 = cx - crop_sz * 0.5f;
            float y0 = cy - crop_sz * 0.5f;
            float step = crop_sz / (float)FAS_SIZE;
            size_t fp = (size_t)FAS_SIZE * FAS_SIZE;
            float *fr = eng->fas_buf;
            float *fg = eng->fas_buf + fp;
            float *fb = eng->fas_buf + fp * 2;

            for (int dy = 0; dy < FAS_SIZE; dy++) {
                float sy_f = y0 + ((float)dy + 0.5f) * step;
                int sy = reflect101((int)floorf(sy_f), height);
                const uint8_t *y_row = y_plane + (size_t)sy * y_stride;
                const uint8_t *uv_row = uv_plane + (size_t)(sy >> 1) * uv_stride;
                size_t roff = (size_t)dy * FAS_SIZE;
                for (int dx = 0; dx < FAS_SIZE; dx++) {
                    float sx_f = x0 + ((float)dx + 0.5f) * step;
                    int sx = reflect101((int)floorf(sx_f), width);
                    int uvx = (sx >> 1) << 1;
                    float r, g, bl;
                    ycbcr_to_rgb(y_row[sx], uv_row[uvx], uv_row[uvx + 1], &r, &g, &bl);
                    fr[roff + dx] = r * (1.0f / 255.0f);
                    fg[roff + dx] = g * (1.0f / 255.0f);
                    fb[roff + dx] = bl * (1.0f / 255.0f);
                }
            }
            float prob = 1.0f;
            if (run_fas_liveness(eng, &prob) == 0) {
                out->spoof_checked = 1;
                out->liveness_score = prob;
            }
        }
        out->fas_ms = (int)(now_ms() - t_fas0);
        if (out->spoof_checked && out->liveness_score < min_liveness) {
            pthread_mutex_unlock(&eng->mu);
            return 1;
        }
    }

    double t_emb0 = now_ms();
    int rc = run_rec_embedding(eng, out->embedding, &out->embedding_dim);
    out->emb_ms = (int)(now_ms() - t_emb0);
    pthread_mutex_unlock(&eng->mu);
    return rc == 0 ? 1 : -1;
}

int erhai_ort_extract_rgba(ErhaiOrtEngine *eng,
                           const uint8_t *rgba, int stride,
                           int width, int height,
                           float score_threshold,
                           int run_fas,
                           float min_liveness,
                           ErhaiOrtResult *out) {
    if (!eng || !rgba || !out || width <= 0 || height <= 0) return -1;
    memset(out, 0, sizeof(*out));
    out->liveness_score = 1.0f;
    pthread_mutex_lock(&eng->mu);

    double t0 = now_ms();
    float scale_x = (float)YUNET_SIZE / (float)width;
    float scale_y = (float)YUNET_SIZE / (float)height;
    float scale = scale_x < scale_y ? scale_x : scale_y;
    int dst_w = (int)lrintf((float)width * scale);
    int dst_h = (int)lrintf((float)height * scale);
    if (dst_w > YUNET_SIZE) dst_w = YUNET_SIZE;
    if (dst_h > YUNET_SIZE) dst_h = YUNET_SIZE;

    size_t plane_sz = (size_t)YUNET_SIZE * YUNET_SIZE;
    memset(eng->yunet_buf, 0, plane_sz * 3 * sizeof(float));
    float *ch_b = eng->yunet_buf;
    float *ch_g = eng->yunet_buf + plane_sz;
    float *ch_r = eng->yunet_buf + plane_sz * 2;

    float inv_scale = 1.0f / scale;
    for (int dy = 0; dy < dst_h; dy++) {
        int sy = (int)((float)dy * inv_scale);
        if (sy >= height) sy = height - 1;
        const uint8_t *row = rgba + (size_t)sy * stride;
        size_t roff = (size_t)dy * YUNET_SIZE;
        for (int dx = 0; dx < dst_w; dx++) {
            int sx = (int)((float)dx * inv_scale);
            if (sx >= width) sx = width - 1;
            const uint8_t *p = row + sx * 4;
            ch_r[roff + dx] = (float)p[0];
            ch_g[roff + dx] = (float)p[1];
            ch_b[roff + dx] = (float)p[2];
        }
    }

    int det = run_yunet_best_face(eng, scale, width, height, score_threshold, out);
    double t1 = now_ms();
    out->det_ms = (int)(t1 - t0);
    if (det <= 0) {
        pthread_mutex_unlock(&eng->mu);
        return det;
    }

    out->has_eyes = validate_landmarks_5pt(out, width, height, &out->yaw_deg, &out->roll_deg);

    float a, b, tx, ty;
    if (!compute_dst_to_src_similarity(out->kps, &a, &b, &tx, &ty)) {
        out->found = 0;
        pthread_mutex_unlock(&eng->mu);
        return 0;
    }

    size_t mp = (size_t)REC_SIZE * REC_SIZE;
    float *mr = eng->rec_buf;
    float *mg = eng->rec_buf + mp;
    float *mb = eng->rec_buf + mp * 2;
    float oob_val = normalize_rec_pixel(0.0f, eng->rec_norm_mode);
    double sum_lum = 0.0;

    for (int dy = 0; dy < REC_SIZE; dy++) {
        size_t roff = (size_t)dy * REC_SIZE;
        for (int dx = 0; dx < REC_SIZE; dx++) {
            float fx = a * (float)dx - b * (float)dy + tx;
            float fy = b * (float)dx + a * (float)dy + ty;
            int ix = (int)lrintf(fx);
            int iy = (int)lrintf(fy);
            if (ix < 0 || iy < 0 || ix >= width || iy >= height) {
                mr[roff + dx] = oob_val;
                mg[roff + dx] = oob_val;
                mb[roff + dx] = oob_val;
                continue;
            }
            const uint8_t *p = rgba + (size_t)iy * stride + ix * 4;
            float r = (float)p[0], g = (float)p[1], bl = (float)p[2];
            sum_lum += (0.299 * r + 0.587 * g + 0.114 * bl) / 255.0;
            mr[roff + dx] = normalize_rec_pixel(r, eng->rec_norm_mode);
            mg[roff + dx] = normalize_rec_pixel(g, eng->rec_norm_mode);
            mb[roff + dx] = normalize_rec_pixel(bl, eng->rec_norm_mode);
        }
    }
    out->brightness = (float)(sum_lum / (double)mp);

    double t_fas0 = now_ms();
    if (run_fas && eng->fas_sess && eng->fas_buf) {
        float bx = out->x * (float)width;
        float by = out->y * (float)height;
        float bw = out->w * (float)width;
        float bh = out->h * (float)height;
        float max_dim = bw > bh ? bw : bh;
        float crop_sz = max_dim * FAS_EXPANSION;
        if (crop_sz >= 8.0f) {
            float cx = bx + bw * 0.5f;
            float cy = by + bh * 0.5f;
            float x0 = cx - crop_sz * 0.5f;
            float y0 = cy - crop_sz * 0.5f;
            float step = crop_sz / (float)FAS_SIZE;
            size_t fp = (size_t)FAS_SIZE * FAS_SIZE;
            float *fr = eng->fas_buf;
            float *fg = eng->fas_buf + fp;
            float *fb = eng->fas_buf + fp * 2;

            for (int dy = 0; dy < FAS_SIZE; dy++) {
                float sy_f = y0 + ((float)dy + 0.5f) * step;
                int sy = reflect101((int)floorf(sy_f), height);
                const uint8_t *row = rgba + (size_t)sy * stride;
                size_t roff = (size_t)dy * FAS_SIZE;
                for (int dx = 0; dx < FAS_SIZE; dx++) {
                    float sx_f = x0 + ((float)dx + 0.5f) * step;
                    int sx = reflect101((int)floorf(sx_f), width);
                    const uint8_t *p = row + sx * 4;
                    fr[roff + dx] = (float)p[0] * (1.0f / 255.0f);
                    fg[roff + dx] = (float)p[1] * (1.0f / 255.0f);
                    fb[roff + dx] = (float)p[2] * (1.0f / 255.0f);
                }
            }
            float prob = 1.0f;
            if (run_fas_liveness(eng, &prob) == 0) {
                out->spoof_checked = 1;
                out->liveness_score = prob;
            }
        }
        out->fas_ms = (int)(now_ms() - t_fas0);
        if (out->spoof_checked && out->liveness_score < min_liveness) {
            pthread_mutex_unlock(&eng->mu);
            return 1;
        }
    }

    double t_emb0 = now_ms();
    int rc = run_rec_embedding(eng, out->embedding, &out->embedding_dim);
    out->emb_ms = (int)(now_ms() - t_emb0);
    pthread_mutex_unlock(&eng->mu);
    return rc == 0 ? 1 : -1;
}
