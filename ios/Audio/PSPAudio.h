#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int psp_audio_start(void);
void psp_audio_pause(void);
void psp_audio_resume(void);
void psp_audio_stop(void);

void psp_audio_push(const int16_t *samples, uint32_t frames);
void psp_audio_set_volume(float volume);
void psp_audio_set_muted(int muted);

uint64_t psp_audio_underruns(void);
uint64_t psp_audio_overruns(void);

#ifdef __cplusplus
}
#endif
