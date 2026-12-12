#include "NativeEcho.h"
#include <speex/speex_echo.h>
#include <math.h>
#include <stdlib.h>

typedef struct { SpeexEchoState *filter; int heard_reference; int quiet_frames; } LectureEcho;
void *LectureEchoCreate(void) {
    LectureEcho *state = calloc(1, sizeof(*state));
    if (!state) return NULL;
    state->filter = speex_echo_state_init(160, 4096);
    if (!state->filter) { free(state); return NULL; }
    int rate = 16000; speex_echo_ctl(state->filter, SPEEX_ECHO_SET_SAMPLING_RATE, &rate);
    return state;
}
void LectureEchoDestroy(void *opaque) {
    LectureEcho *state=opaque;
    if (state) { speex_echo_state_destroy(state->filter); free(state); }
}
void LectureEchoReset(void *opaque) {
    LectureEcho *state=opaque;
    if (state) { speex_echo_state_reset(state->filter); state->heard_reference=0; state->quiet_frames=0; }
}
static short sample(float value) {
    return (short)(fmaxf(-1.f, fminf(1.f, isfinite(value) ? value : 0.f))*32767.f);
}
void LectureEchoProcess(void *opaque, const float *microphone, const float *reference, float *output) {
    LectureEcho *state=opaque;
    short near[160], far[160], clean[160]; double energy=0;
    for (int i=0;i<160;i++) {
        near[i]=sample(microphone[i]); far[i]=sample(reference[i]); energy+=(double)far[i]*far[i];
    }
    if (energy>16) { state->heard_reference=1; state->quiet_frames=0; }
    else if (state->quiet_frames<36) state->quiet_frames++;
    if (!state->heard_reference || state->quiet_frames>=36) {
        // Keep standalone microphone speech uncoloured. Allow 350ms after
        // playback stops for the room's acoustic tail before bypassing AEC.
        if (state->heard_reference) LectureEchoReset(state);
        for(int i=0;i<160;i++) output[i]=isfinite(microphone[i])?microphone[i]:0.f;
        return;
    }
    speex_echo_cancellation(state->filter, near, far, clean);
    for (int i=0;i<160;i++) output[i]=(float)clean[i]/32768.f;
}
