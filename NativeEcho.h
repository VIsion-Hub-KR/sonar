#ifndef LECTURE_NATIVE_ECHO_H
#define LECTURE_NATIVE_ECHO_H
// All calls run on the existing serial capture queue. 160 samples = 10ms.
void *LectureEchoCreate(void);
void LectureEchoDestroy(void *state);
void LectureEchoReset(void *state);
void LectureEchoProcess(void *state, const float *microphone, const float *reference, float *output);
#endif
