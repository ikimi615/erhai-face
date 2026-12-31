#ifndef ERHAI_ORT_SHIM_H
#define ERHAI_ORT_SHIM_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ERHAI_MAX_EMB_DIM 512

/* Input pixel normalization mode for the 112x112 face recognition model */
#define ERHAI_NORM_ARCFACE 0  /* RGB [-1..1]: (x - 127.5) / 127.5 (InsightFace w600k_mbf) */
#define ERHAI_NORM_RAW255  1  /* RGB [0..255]: OpenCV Zoo SFace (face_recognition_sface)  */

typedef struct ErhaiOrtEngine ErhaiOrtEngine;

typedef struct {
    int found;                          /* 1 if face detected, 0 if noFace */
    int has_eyes;                       /* 1 if 5 landmarks satisfy upright facial topology */
    int spoof_checked;                  /* 1 if MiniFASNetV2 silent anti-spoofing executed */
    float liveness_score;               /* [0..1] real-face probability (1.0 if not checked) */
    float score;                        /* YuNet detection confidence */
    float x, y, w, h;                   /* normalized [0..1] bbox in original image */
    float kps[10];                      /* 5 landmarks (x,y) in original image pixels */
    float yaw_deg;                      /* estimated head yaw in degrees */
    float roll_deg;                     /* inter-ocular roll angle in degrees */
    float brightness;                   /* mean luminance [0..1] of aligned 112x112 face */
    int embedding_dim;                  /* active embedding dimension (512 for MBF, 128 for SFace) */
    float embedding[ERHAI_MAX_EMB_DIM]; /* L2-normalized embedding */
    int det_ms;                         /* detection + preprocessing ms */
    int fas_ms;                         /* silent anti-spoofing ms */
    int emb_ms;                         /* alignment + embedding ms */
} ErhaiOrtResult;

/* Create an ONNX Runtime engine holding YuNet + recognizer (MBF or SFace) + optional MiniFASNetV2.
 * fas_path may be NULL or empty if the anti-spoofing model is not installed.
 * Returns NULL on failure (writes diagnostic message into err_buf if provided). */
ErhaiOrtEngine *erhai_ort_create(const char *yunet_path,
                                 const char *rec_path,
                                 int rec_norm_mode,
                                 const char *fas_path,
                                 int num_threads,
                                 char *err_buf,
                                 size_t err_len);

void erhai_ort_destroy(ErhaiOrtEngine *eng);

/* Introspect loaded recognizer dimension and whether silent anti-spoofing session is loaded. */
int erhai_ort_embedding_dim(const ErhaiOrtEngine *eng);
int erhai_ort_has_fas(const ErhaiOrtEngine *eng);

/* Run full detection + 5-point topology validation + optional MiniFASNetV2 anti-spoofing +
 * 5-point ArcFace/SFace alignment + L2-normalized embedding directly on native YCbCr 420v
 * (BT.709 video range) bi-planar buffer (zero copy, zero CoreImage). */
int erhai_ort_extract_nv12(ErhaiOrtEngine *eng,
                           const uint8_t *y_plane, int y_stride,
                           const uint8_t *uv_plane, int uv_stride,
                           int width, int height,
                           float score_threshold,
                           int run_fas,
                           float min_liveness,
                           ErhaiOrtResult *out);

/* Run full detection + 5-point topology validation + optional MiniFASNetV2 anti-spoofing +
 * 5-point ArcFace/SFace alignment + L2-normalized embedding on RGBA8 buffer. */
int erhai_ort_extract_rgba(ErhaiOrtEngine *eng,
                           const uint8_t *rgba, int stride,
                           int width, int height,
                           float score_threshold,
                           int run_fas,
                           float min_liveness,
                           ErhaiOrtResult *out);

/* Process & secret-memory hardening utilities */
void erhai_secure_zero(void *ptr, size_t len);
uint8_t *erhai_secret_alloc(size_t len, int *out_locked);
void erhai_secret_free(uint8_t *ptr, size_t len, int was_locked);
void erhai_harden_process(int deny_debugger_attach);

#ifdef __cplusplus
}
#endif

#endif /* ERHAI_ORT_SHIM_H */
