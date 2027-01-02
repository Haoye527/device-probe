/* tinyasr C API 声明，与上游 dkaraush/tinyasr 仓库 include/tinyasr.h 一致
 * （https://github.com/dkaraush/tinyasr ，Apache-2.0）。
 * 这里只保留闻声用到的函数；上游完整头文件在 CI 时也会拷进 Vendor/TinyASR/include。
 * 音频格式：16 kHz 单声道 float，范围 [-1, 1]。一次识别只能传一个语言代码，
 * 中文简体用 "zh-Hans"。tinyasr_file_next 返回的 JSON 字符串归对象所有，
 * 只在下一次调用前有效，用完立刻拷贝。 */
#ifndef TINYASR_H
#define TINYASR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct tinyasr_models tinyasr_models;
typedef struct tinyasr_session tinyasr_session;
typedef struct tinyasr_file tinyasr_file;

uint32_t tinyasr_version(void);

/* 从磁盘路径加载模型：asr_path 为解压后的 .tzf，vad_path 为解压后的 silero_vad.onnx。
 * 失败返回 NULL，原因写进 err。 */
tinyasr_models *tinyasr_load_file(const char *asr_path, const char *vad_path, char *err, size_t err_len);

void tinyasr_free(tinyasr_models *m);

uint32_t tinyasr_lang_count(const tinyasr_models *m);
const char *tinyasr_lang(const tinyasr_models *m, uint32_t i);

void tinyasr_set_threads(tinyasr_models *m, uint32_t threads);

/* 文件转写：lang 恰好一个语言代码，beam 传 0 用默认（4）。
 * 失败返回 NULL，原因写进 err。 */
tinyasr_file *tinyasr_file_new(const tinyasr_models *m, const char *lang, uint32_t beam, char *err, size_t err_len);

void tinyasr_file_push(tinyasr_file *f, const float *pcm, size_t n);
void tinyasr_file_finish(tinyasr_file *f);
const char *tinyasr_file_lang(const tinyasr_file *f);

/* 返回一段 JSON 数组 [{"text","start","end"}, ...]（秒），或 NULL 表示需要更多音频/已读完。 */
const char *tinyasr_file_next(tinyasr_file *f);

float tinyasr_file_progress(const tinyasr_file *f);
float tinyasr_file_position(const tinyasr_file *f);
void tinyasr_file_free(tinyasr_file *f);


/* ---- 流式识别（录音实时出字）----
 * session_new 的 clock 是返回秒数的函数指针，传 NULL 用库内默认时钟；
 * beam 传 0 用默认（4），low_cpu 非 0 为低功耗模式。
 * push/finish 返回 JSON 事件数组字符串（归对象所有，下一次调用前有效）：
 *   [{"type":"commit","words":[{"text","start","end","join"},...]},
 *    {"type":"partial","open":[...],"tail":[...]},
 *    {"type":"eou","at":秒,"p":概率}]
 * commit 的 words 是定稿追加；partial 的 open+tail 替换上一版未定稿。 */
typedef double (*tinyasr_clock_fn)(void);

tinyasr_session *tinyasr_session_new(const tinyasr_models *m, const char *lang,
                                     tinyasr_clock_fn clock, uint32_t beam, int low_cpu,
                                     char *err, size_t err_len);
const char *tinyasr_session_push(tinyasr_session *s, const float *pcm, size_t n);
const char *tinyasr_session_finish(tinyasr_session *s);
void tinyasr_session_free(tinyasr_session *s);

/* ---- TinyLID 自动语种识别（include/tinylid.h）----
 * 模型文件 models/tinylid.bin.gz 解压后的 tinylid.bin，整文件字节传入。
 * set_vad 传入 silero_vad.onnx 字节，只听人声段。
 * detect: pcm 为 16kHz 单声道 float；candidates 为逗号分隔候选语言代码
 * （传 NULL 在全部 78 种里选）；成功返回 1，lang 写识别代码，prob 写概率。 */
typedef struct TinylidModel TinylidModel;

TinylidModel *tinylid_load(const uint8_t *data, size_t len);
int32_t tinylid_set_vad(TinylidModel *lid, const uint8_t *vad_data, size_t vad_len);
void tinylid_set_threads(TinylidModel *lid, uint32_t threads);
int32_t tinylid_detect(TinylidModel *lid, const float *pcm, size_t n,
                   const char *candidates, char *lang, size_t lang_len, float *prob);
void tinylid_free(TinylidModel *lid);

#ifdef __cplusplus
}
#endif

#endif /* TINYASR_H */
